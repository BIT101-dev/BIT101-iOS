#if DEBUG
import StorageCore
import Foundation
import UIKit
import MapKit
import PhotosUI
import QuickLook

@MainActor
enum UITestAccessibilityActions {
    static var openedExternalURL: String?
    private final class FrameClock: NSObject {
        var keyboardVisible = false
        override init() {
            super.init()
            CADisplayLink(target: self, selector: #selector(tick)).add(to: .main, forMode: .common)
            for name in [
                UIResponder.keyboardWillShowNotification, UIResponder.keyboardDidShowNotification,
            ] {
                NotificationCenter.default.addObserver(
                    self, selector: #selector(keyboardShown), name: name, object: nil)
            }
            NotificationCenter.default.addObserver(
                self, selector: #selector(keyboardHidden),
                name: UIResponder.keyboardDidHideNotification, object: nil)
        }
        @objc private func tick() { UITestAccessibilityActions.invalidate() }
        @objc private func keyboardShown() { keyboardVisible = true }
        @objc private func keyboardHidden() { keyboardVisible = false }
    }
    private static let frameClock = FrameClock()
    private static var cachedTree: Element?
    private static var treeBuilt = false
    private static var currentScope = ""
    private static weak var presentedController: UIViewController?
    static weak var occlusionView: UIView?
    private static var presentationGeneration = 0

    static func invalidate() {
        cachedTree = nil
        treeBuilt = false
    }

    @discardableResult static func observe() -> String {
        _ = tree()
        return currentScope
    }

    struct Element {
        let object: NSObject
        let attributes: [String: Any]
        let children: [Element]
        let scroll: UIScrollView?

        var descendants: [Element] {
            var result: [Element] = []
            appendDescendants(into: &result)
            return result
        }

        private func appendDescendants(into result: inout [Element]) {
            for child in children {
                result.append(child)
                child.appendDescendants(into: &result)
            }
        }
    }

    static func read(_ parameters: [String: String]) throws -> Data {
        if parameters["command"] == "query-activate", parameters["hittable"] == "1",
            performVisibleMenuAction(parameters["label"] ?? "")
        {
            invalidate()
            return Data("control".utf8)
        }
        guard let query = parameters["query"],
            let steps = try JSONSerialization.jsonObject(with: Data(query.utf8))
                as? [[String: String]],
            let root = tree()
        else { return Data("native".utf8) }
        if parameters["command"] == "query",
            !steps.contains(where: { ["5", "7"].contains($0["type"] ?? "") }),
            root.descendants.contains(where: {
                [5, 7].contains($0.attributes["elementType"] as? Int ?? -1)
            })
        {
            return Data("native".utf8)
        }
        var elements = [root]
        for step in steps {
            if let type = step["type"].flatMap(Int.init) {
                elements = elements.flatMap(\.descendants).filter {
                    let actual = $0.attributes["elementType"] as? Int
                    return type == 0 || actual == type || type == 49 && actual == 52
                }
            } else if let format = step["predicate"] {
                if format.contains("hittable") { return Data("native".utf8) }
                let predicate = NSPredicate(format: format)
                elements = elements.filter { predicate.evaluate(with: $0.attributes) }
            } else if step["first"] != nil {
                elements = elements.first.map { [$0] } ?? []
            }
        }
        if parameters["command"] == "query-accessibility-action" {
            guard let element = elements.first, element.attributes["enabled"] as? Bool == true,
                let name = parameters["name"]
            else { return Data("action missing".utf8) }
            let performed: Bool
            if name == "activate" {
                performed = element.object.accessibilityActivate()
            } else if let action = element.object.accessibilityCustomActions?.first(where: {
                $0.name == name
            }) {
                if let handler = action.actionHandler {
                    performed = handler(action)
                } else if let target = action.target {
                    performed = UIApplication.shared.sendAction(
                        action.selector, to: target, from: action, for: nil)
                } else {
                    performed = false
                }
            } else {
                performed = false
            }
            invalidate()
            return Data((performed ? "performed" : "action failed").utf8)
        }
        if parameters["command"] == "query-activate" {
            guard let element = elements.first, parameters["hittable"] == "1",
                element.attributes["enabled"] as? Bool == true
            else { return Data("native".utf8) }
            let attributes = element.attributes
            func activate() {}
            invalidate()
            let target = element.object
            let control = control(for: target)
            if let control, let hitIdentifier = identifier(of: control), !hitIdentifier.isEmpty,
                hitIdentifier != identifier(of: target)
            {
                return Data("native".utf8)
            }
            if control?.showsMenuAsPrimaryAction == true { return Data("native".utf8) }
            if let control, control.isEnabled, control.isContextMenuInteractionEnabled {
                guard identifier(of: target) == "BackButton" else { return Data("native".utf8) }
                guard #available(iOS 17.4, *) else { return Data("native".utf8) }
                control.performPrimaryAction()
                activate()
                return Data("control".utf8)
            }
            if let control = control as? UISwitch, control.isEnabled {
                control.setOn(!control.isOn, animated: false)
                control.sendActions(for: .valueChanged)
                activate()
                return Data("control".utf8)
            }
            if performBarButton(
                [
                    "identifier": attributes["identifier"] as? String ?? "",
                    "label": attributes["label"] as? String ?? "",
                ], control: control)
            {
                activate()
                return Data("control".utf8)
            }
            if target.accessibilityActivate() {
                activate()
                return Data("activated".utf8)
            }
            if let control, control.isEnabled,
                control.allControlEvents.contains(.primaryActionTriggered)
                    || control.allControlEvents.contains(.touchUpInside)
            {
                control.sendActions(
                    for: control.allControlEvents.contains(.primaryActionTriggered)
                        ? .primaryActionTriggered : .touchUpInside)
                activate()
                return Data("control".utf8)
            }
            return Data("native".utf8)
        }
        if parameters["command"] == "query-reveal" {
            guard let element = elements.first, let scroll = element.scroll,
                scroll.isScrollEnabled, !scroll.isPagingEnabled,
                scroll.contentSize.width <= scroll.bounds.width,
                let window = scroll.window, let values = element.attributes["frame"] as? [Double]
            else { return Data("native".utf8) }
            let frame = CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
            guard !frame.isEmpty else { return Data("native".utf8) }
            let rect = scroll.convert(
                window.convert(frame, from: window.screen.coordinateSpace), from: window)
            scroll.scrollRectToVisible(rect, animated: false)
            invalidate()
            return Data("revealed".utf8)
        }
        if parameters["command"] == "query-input" {
            guard let element = elements.first,
                let frame = element.attributes["frame"] as? [Double]
            else { return Data("native".utf8) }
            invalidate()
            let response = input([
                "x": String(frame[0] + frame[2] / 2), "y": String(frame[1] + frame[3] / 2),
                "text": parameters["text"] ?? "",
            ])
            return Data((response == "input target missing" ? "native" : response).utf8)
        }
        if steps.contains(where: { $0["type"] == "49" }),
            elements.first?.attributes["elementType"] as? Int == 52
        {
            return Data("native".utf8)
        }
        return try JSONSerialization.data(withJSONObject: elements.map(\.attributes))
    }
    static func tree() -> Element? {
        _ = frameClock
        if treeBuilt { return cachedTree }
        cachedTree = makeTree()
        treeBuilt = true
        return cachedTree
    }

    private static func makeTree() -> Element? {
        guard UIApplication.shared.applicationState == .active else { return nil }
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).filter { !$0.isHidden && $0.windowLevel == .normal }
        guard let window = windows.last, var controller = window.rootViewController,
            !platform(controller)
        else { return nil }
        while let presented = controller.presentedViewController { controller = presented }
        guard
            controller.view.convert(controller.view.bounds, to: window).intersects(
                window.bounds)
        else { return nil }
        func navigationPath(in view: UIView) -> [String] {
            guard !view.isHidden, view.alpha > 0 else { return [] }
            if let bar = view as? UINavigationBar {
                return (bar.items ?? []).compactMap(\.title)
            }
            if let bar = view as? UITabBar {
                return [bar.selectedItem?.title].compactMap { $0 }
            }
            return view.subviews.flatMap { navigationPath(in: $0) }
        }
        let scenario = AppUITestBootstrap.environment["BIT101_UI_TEST_CASE"] ?? "UIAutomation"
        let navigation = navigationPath(in: controller.view)
        var modal = [(controller as? UIAlertController)?.title].compactMap { $0 }
        if controller !== window.rootViewController {
            if presentedController !== controller {
                presentationGeneration += 1
                presentedController = controller
            }
            modal.append("presentation:\(presentationGeneration)")
        } else {
            presentedController = nil
        }
        currentScope = ([scenario] + navigation + modal).joined(separator: " / ")
        var visited = Set<ObjectIdentifier>()
        var occurrenceFrames: [String: [CGRect]] = [:]
        guard
            var content = makeElement(
                controller.view, window: window, visited: &visited,
                occurrenceFrames: &occurrenceFrames
            )
        else { return nil }
        if let alert = controller as? UIAlertController {
            var attributes = content.attributes
            attributes["elementType"] = alert.preferredStyle == .alert ? 7 : 5
            attributes["label"] = alert.title ?? ""
            content = Element(
                object: content.object, attributes: attributes, children: content.children,
                scroll: nil)
        }
        let windowAttributes: [String: Any] = [
            "identifier": "", "label": "", "elementType": 4, "exists": true, "enabled": true,
            "selected": false,
            "frame": [
                Double(window.frame.minX), Double(window.frame.minY), Double(window.frame.width),
                Double(window.frame.height),
            ],
        ]
        return Element(
            object: window,
            attributes: windowAttributes.merging(["elementType": 2]) { _, type in type },
            children: [
                Element(
                    object: window, attributes: windowAttributes, children: [content], scroll: nil)
            ], scroll: nil)
    }

    private static func makeElement(
        _ object: NSObject, window: UIWindow, scroll inherited: UIScrollView? = nil,
        identityPath: [String] = [], visited: inout Set<ObjectIdentifier>,
        occurrenceFrames: inout [String: [CGRect]]
    ) -> Element? {
        guard visited.insert(ObjectIdentifier(object)).inserted else { return nil }
        if object is UIDatePicker || object is UIPickerView { return nil }
        if object.accessibilityElementsHidden { return nil }
        if let view = object as? UIView, view.isHidden || view.alpha == 0 { return nil }
        let frame = object.accessibilityFrame
        var scroll = inherited
        if let view = object as? UIView {
            var ancestor: UIView? = view
            while let candidate = ancestor {
                if let container = candidate as? UIScrollView {
                    scroll = container
                    break
                }
                ancestor = candidate.superview
            }
        }
        let accessible = object.isAccessibilityElement
        let traits = object.accessibilityTraits
        let (type, inputView) = elementType(
            object, window: window, accessible: accessible, traits: traits, frame: frame)
        var label = object.accessibilityLabel ?? ""
        var id = identifier(of: object) ?? ""
        if let bar = object as? UINavigationBar {
            label = bar.topItem?.title ?? label
            if id.isEmpty { id = label }
        }
        var value = object.accessibilityValue
        var placeholder = ""
        if let field = (object as? UITextField)
            ?? (type == 49 || type == 50 ? inputView as? UITextField : nil)
        {
            value =
                field.isSecureTextEntry
                ? String(repeating: "•", count: field.text?.count ?? 0) : field.text
            placeholder = field.placeholder ?? field.attributedPlaceholder?.string ?? ""
            if label.isEmpty && !placeholder.isEmpty { label = placeholder }
        } else if let field = (object as? UITextView)
            ?? (type == 52 ? inputView as? UITextView : nil)
        {
            value = field.text
        } else if let control = object as? UISwitch {
            value = control.isOn ? "1" : "0"
        }
        let enabled =
            !traits.contains(.notEnabled) && (object as? UIControl)?.isEnabled != false
        var selected =
            traits.contains(.selected) || (object as? UIControl)?.isSelected == true
        if type == 9 {
            var container: Any? = object
            var ancestors = Set<ObjectIdentifier>()
            while let element = container as? NSObject,
                ancestors.insert(ObjectIdentifier(element)).inserted
            {
                if let view = element as? UIView {
                    if let segmented = view as? UISegmentedControl,
                        segmented.selectedSegmentIndex >= 0,
                        let title = segmented.titleForSegment(
                            at: segmented.selectedSegmentIndex)
                    {
                        selected = label == title
                    }
                    container = view.superview
                } else {
                    container = (element as? UIAccessibilityElement)?.accessibilityContainer
                }
            }
        }
        var instance = ""
        let scrollContainer = [26, 32, 46].contains(type) && !id.isEmpty
        if (scrollContainer
            || accessible && [9, 33, 37, 40, 41, 42, 45, 49, 50, 52, 79].contains(type))
            && (!id.isEmpty || !label.isEmpty)
        {
            let key = UITestControlIdentity.key(
                scope: currentScope, ancestors: identityPath, identifier: id,
                label: label, type: type)
            var frames = occurrenceFrames[key, default: []]
            let ordinal = frames.firstIndex(of: frame) ?? frames.count
            if ordinal == frames.count {
                frames.append(frame)
                occurrenceFrames[key] = frames
            }
            instance = key + "#\(ordinal)"
        }
        var attributes: [String: Any] = [
            "identifier": id, "label": label, "elementType": type, "scope": currentScope,
            "instance": instance, "placeholderValue": placeholder, "exists": true,
            "enabled": enabled, "selected": selected,
            "frame": [
                Double(frame.minX), Double(frame.minY), Double(frame.width),
                Double(frame.height),
            ],
        ]
        if let value { attributes["value"] = value }
        let childIdentityPath = id.isEmpty ? identityPath : identityPath + [id]
        var children: [Element] = []
        let count = object.accessibilityElementCount()
        if count != NSNotFound && count > 0
            && !object.accessibilityTraits.contains(.adjustable)
        {
            for index in 0..<count {
                if let child = object.accessibilityElement(at: index) as? NSObject,
                    let element = makeElement(
                        child, window: window, scroll: scroll, identityPath: childIdentityPath,
                        visited: &visited, occurrenceFrames: &occurrenceFrames)
                {
                    children.append(element)
                }
            }
        }
        if let view = object as? UIView {
            children += view.subviews.compactMap {
                makeElement(
                    $0, window: window, scroll: scroll, identityPath: childIdentityPath,
                    visited: &visited, occurrenceFrames: &occurrenceFrames)
            }
        }
        return Element(
            object: object, attributes: attributes, children: children, scroll: scroll)
    }

    private static func platform(_ controller: UIViewController) -> Bool {
        controller is PHPickerViewController || controller is QLPreviewController
            || controller is UIActivityViewController
            || controller is UIImagePickerController
            || controller is UIDocumentPickerViewController
            || controller.children.contains(where: platform)
            || controller.presentedViewController.map(platform) == true
    }

    static func finishInput() -> String {
        if let input = focusedInput(), let accessory = input.inputAccessoryView as? UIToolbar,
            let item = accessory.items?.first(where: {
                $0.accessibilityIdentifier == "keyboard.dismiss"
            }), let button = item.customView as? UIButton
        {
            button.sendActions(for: .touchUpInside)
            return "finished"
        }
        func item(in view: UIView) -> UIBarButtonItem? {
            if let toolbar = view as? UIToolbar,
                let item = toolbar.items?.first(where: {
                    $0.accessibilityIdentifier == "keyboard.dismiss"
                })
            {
                return item
            }
            return view.subviews.lazy.compactMap { item(in: $0) }.first
        }
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            for window in scene.windows where !window.isHidden {
                if let item = item(in: window), let button = item.customView as? UIButton {
                    button.sendActions(for: .touchUpInside)
                    return "finished"
                }
            }
        }
        return "input toolbar missing"
    }

    private static func focusedInput() -> (UIResponder & UITextInput)? {
        func find(_ view: UIView) -> (UIResponder & UITextInput)? {
            if view.isFirstResponder, view is UITextField || view is UITextView,
                let input = view as? (UIResponder & UITextInput)
            {
                return input
            }
            return view.subviews.lazy.compactMap(find).first
        }
        return UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).lazy.compactMap(find).first
    }

    static func safeAreaFrame() throws -> Data {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeWindows = scenes.filter { $0.activationState == .foregroundActive }
            .flatMap(\.windows)
        let normalWindows = scenes.flatMap(\.windows)
            .filter { !$0.isHidden && $0.windowLevel == .normal }
        guard let window = activeWindows.first(where: \.isKeyWindow) ?? normalWindows.last,
            let scene = window.windowScene
        else { throw CocoaError(.coderInvalidValue) }
        let frame = window.convert(
            window.safeAreaLayoutGuide.layoutFrame, to: scene.screen.coordinateSpace)
        return try JSONEncoder().encode(frame)
    }

    static func keyboardState(returnTitle: String? = nil) -> String {
        guard let returnTitle else {
            return focusedInput() != nil || frameClock.keyboardVisible ? "active" : "hidden"
        }
        return alertKeyboardState(returnTitle: returnTitle)
    }

    private static func alertKeyboardState(returnTitle: String) -> String {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
        for window in windows {
            var controller = window.rootViewController
            while let presented = controller?.presentedViewController { controller = presented }
            guard let alert = controller as? UIAlertController else { continue }
            let commands = alert.keyCommands ?? []
            let hasReturnCommand = commands.contains {
                $0.input == "\r" && $0.modifierFlags.isEmpty
            }
            if alert.preferredAction?.title == returnTitle,
                alert.preferredAction?.isEnabled == true, hasReturnCommand
            {
                return "ready"
            }
            let preferred = alert.preferredAction?.title ?? "none"
            let enabled = alert.preferredAction?.isEnabled == true
            let inputs = commands.map { String(reflecting: $0.input) }.joined(separator: ",")
            return "waiting: preferred=\(preferred), enabled=\(enabled), commands=\(inputs)"
        }
        return "waiting"
    }

    static func selectInput() -> String {
        func select(in view: UIView) -> Bool {
            if view.isFirstResponder, let input = view as? UITextInput,
                let range = input.textRange(
                    from: input.beginningOfDocument, to: input.endOfDocument)
            {
                input.selectedTextRange = range
                return true
            }
            return view.subviews.contains(where: select)
        }
        return UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).contains(where: { select(in: $0) })
            ? "selected" : "input focus missing"
    }

    static func input(_ parameters: [String: String]) -> String {
        guard UIApplication.shared.applicationState == .active else { return "native" }
        guard let x = parameters["x"].flatMap(Double.init),
            let y = parameters["y"].flatMap(Double.init), let text = parameters["text"]
        else { return "invalid input" }
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            for window in scene.windows.reversed()
            where !window.isHidden && window.windowLevel == .normal {
                let point = window.convert(CGPoint(x: x, y: y), from: scene.screen.coordinateSpace)
                if let result = enterTextInWindow(window, at: point, text: text) { return result }
            }
        }
        return "input target missing"
    }

    private static func enterTextInWindow(
        _ window: UIWindow, at point: CGPoint, text: String
    ) -> String? {
        var view = window.hitTest(point, with: nil)
        while let candidate = view {
            if candidate is UITextField || candidate is UITextView,
                let input = candidate as? (UIView & UITextInput)
            {
                guard input.isFirstResponder else { return "input focus missing" }
                guard
                    let range = input.textRange(
                        from: input.beginningOfDocument, to: input.endOfDocument)
                else { return "input range missing" }
                input.selectedTextRange = range
                input.insertText(text)
                return "entered"
            }
            view = candidate.superview
        }
        return nil
    }

    static func activate(_ parameters: [String: String]) -> String {
        if performVisibleMenuAction(parameters["label"] ?? "") { return "control" }
        guard let element = button(parameters) else { return "native" }
        let control = control(for: element)
        if control?.showsMenuAsPrimaryAction == true { return "native" }
        if let control, control.isEnabled, control.isContextMenuInteractionEnabled {
            guard parameters["identifier"] == "BackButton", #available(iOS 17.4, *) else {
                return "native"
            }
            control.performPrimaryAction()
            return "control"
        }
        if performBarButton(parameters, control: control) { return "control" }
        return element.accessibilityActivate()
            ? "activated" : "native:\(NSStringFromClass(type(of: element)))"
    }

    private static func performVisibleMenuAction(_ title: String) -> Bool {
        guard !title.isEmpty else { return false }
        func action(in menu: UIMenu) -> UIAction? {
            for child in menu.children {
                if let item = child as? UIAction, item.title == title,
                    !item.attributes.contains(.disabled)
                {
                    return item
                }
                if let submenu = child as? UIMenu, let item = action(in: submenu) { return item }
            }
            return nil
        }
        func perform(in view: UIView) -> Bool {
            guard !view.isHidden, view.alpha > 0 else { return false }
            if let control = view as? UIControl, let interaction = control.contextMenuInteraction {
                var selected: UIAction?
                interaction.updateVisibleMenu { menu in
                    selected = action(in: menu)
                    return menu
                }
                if let selected {
                    interaction.dismissMenu()
                    control.sendAction(selected)
                    return true
                }
            }
            return view.subviews.contains(where: perform)
        }
        return UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).filter { !$0.isHidden && $0.windowLevel == .normal }
            .contains(where: perform)
    }
    private static func control(for target: NSObject) -> UIControl? {
        if let control = target as? UIControl { return control }
        let frame = target.accessibilityFrame
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
        for window in windows.reversed() where !window.isHidden && window.windowLevel == .normal {
            let point = window.convert(
                CGPoint(x: frame.midX, y: frame.midY), from: window.screen.coordinateSpace)
            var hit = window.hitTest(point, with: nil)
            while let view = hit, !(view is UIControl) { hit = view.superview }
            if let control = hit as? UIControl { return control }
        }
        return nil
    }
    private static func performBarButton(
        _ parameters: [String: String], control: UIControl?
    ) -> Bool {
        let id = parameters["identifier"] ?? ""
        let label = parameters["label"] ?? ""
        func find(in view: UIView) -> UIBarButtonItem? {
            guard !view.isHidden, view.alpha > 0, !view.accessibilityElementsHidden else {
                return nil
            }
            if let bar = view as? UINavigationBar, let window = bar.window,
                bar.convert(bar.bounds, to: window).intersects(window.bounds),
                let item = bar.topItem
            {
                let items = (item.leftBarButtonItems ?? []) + (item.rightBarButtonItems ?? [])
                for button in items where button.isEnabled && button.menu == nil {
                    let labels = [
                        button.title, button.accessibilityLabel, button.primaryAction?.title,
                    ]
                    if !id.isEmpty && button.accessibilityIdentifier == id
                        || !label.isEmpty && labels.contains(label)
                    {
                        return button
                    }
                }
            }
            return view.subviews.lazy.compactMap { find(in: $0) }.first
        }
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
        for window in windows.reversed() where !window.isHidden && window.windowLevel == .normal {
            guard var controller = window.rootViewController else { continue }
            while let presented = controller.presentedViewController { controller = presented }
            guard !platform(controller), let item = find(in: controller.view) else { continue }
            if let action = item.primaryAction, let control, control.isEnabled {
                control.sendAction(action)
                return true
            }
            if item.primaryAction == nil, let action = item.action,
                UIApplication.shared.sendAction(action, to: item.target, from: item, for: nil)
            {
                return true
            }
        }
        return false
    }
    static func resolve(_ parameters: [String: String]) throws -> Data {
        guard let element = button(parameters) ?? button(parameters, partialLabel: true) else {
            return Data("native".utf8)
        }
        return try JSONEncoder().encode([
            "identifier": identifier(of: element) ?? "", "label": element.accessibilityLabel ?? "",
        ])
    }
    static func identifier(of object: NSObject) -> String? {
        object.responds(to: NSSelectorFromString("accessibilityIdentifier"))
            ? object.value(forKey: "accessibilityIdentifier") as? String : nil
    }

    private static func button(
        _ parameters: [String: String], partialLabel: Bool = false
    ) -> NSObject? {
        let identifier = parameters["identifier"] ?? ""
        let label = parameters["label"] ?? ""
        var visited = Set<ObjectIdentifier>()
        func find(_ object: NSObject) -> NSObject? {
            guard visited.insert(ObjectIdentifier(object)).inserted,
                !object.accessibilityElementsHidden
            else { return nil }
            if let view = object as? UIView, view.isHidden || view.alpha == 0 { return nil }
            if object.accessibilityTraits.contains(.adjustable) { return nil }
            let count = object.accessibilityElementCount()
            if count != NSNotFound && count > 0 {
                for index in (0..<count).reversed() {
                    if let child = object.accessibilityElement(at: index) as? NSObject,
                        let result = find(child)
                    {
                        return result
                    }
                }
            }
            if let view = object as? UIView {
                for child in view.subviews.reversed() {
                    if let result = find(child) { return result }
                }
            }
            let actualIdentifier = Self.identifier(of: object)
            let actualLabel = object.accessibilityLabel ?? ""
            if object.isAccessibilityElement && object.accessibilityTraits.contains(.button),
                (!identifier.isEmpty && actualIdentifier == identifier)
                    || (identifier.isEmpty
                        && (partialLabel ? actualLabel.contains(label) : actualLabel == label))
            {
                return object
            }
            return nil
        }
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).filter { !$0.isHidden && $0.windowLevel == .normal }.reversed()
        for window in windows {
            guard var controller = window.rootViewController else { continue }
            while let presented = controller.presentedViewController { controller = presented }
            guard !platform(controller) else { continue }
            func hasSystemPicker(_ view: UIView) -> Bool {
                view is UIDatePicker || view is UIPickerView
                    || view.subviews.contains(where: hasSystemPicker)
            }
            if !hasSystemPicker(controller.view), let element = find(controller.view) {
                return element
            }
        }
        return nil
    }
}
#endif
