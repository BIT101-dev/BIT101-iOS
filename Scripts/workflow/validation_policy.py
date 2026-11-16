"""Shared workflow registration and platform coverage policy."""

import sys

if sys.version_info < (3, 11):
    raise SystemExit(
        "维护工具需要 Python 3.11 及以上版本；请按 docs/SETUP.md 选择 Homebrew Python。"
    )

SWIFT_SYNTAX_SOURCE_NAMES = (
    "syntax/SwiftSyntaxIndexer.swift",
    "syntax/SwiftSyntaxCalls.swift",
    "syntax/SwiftSyntaxMain.swift",
    "syntax/SwiftSyntaxFacts.swift",
)
SIMULATOR_SHARDS = {"all": 1, "ui": 3}
SIMULATOR_WORKERS = {"app": 1, "ui": 1}
UI_WORKFLOW_TIMEOUT_SECONDS = 60 * 60

MAXIMUM_ATTACHMENT_BYTES = 32 * 1024 * 1024
MAXIMUM_DECODED_MEDIA_BYTES = 48 * 1024 * 1024
MAXIMUM_VIDEO_SECONDS = 30
MAXIMUM_VIDEO_FRAMES = 1800
MAXIMUM_PDF_PAGES = 16
MAXIMUM_REPORT_BYTES = 128 * 1024 * 1024
MEDIA_PROBE_TIMEOUT_SECONDS = 30

APP_TEST_GROUPS = {
    "all",
    "network-smoke",
    "catalyst",
    "schedule",
    "infrastructure",
    "login",
    "extensions",
}
TEST_GROUPS = APP_TEST_GROUPS | {"modules", "ui"}
CORE_GROUPS = {"all", "ui", "restore"}
NETWORK_GROUPS = {"network", "ddl", "school-sms", "community-writes", "community-cleanup"}
SCHOOL_SMS_PROBES = {
    "webvpn": {
        "school.session",
        "schedule.current-term",
        "schedule.terms",
        "schedule.sync",
        "classroom.campuses",
        "classroom.buildings",
        "classroom.occupancy",
    },
    "jwb": {"score.authentication"},
    "jwb_cjd": {"score.transcript"},
    "school_sso_second_factor": {
        "eclass.authentication",
        "eclass.ddl",
        "lexue.calendar",
        "lexue.ddl",
    },
}
RELEASE_GROUPS = {
    "modules",
    "all",
    "catalyst",
    "ui",
    "network",
    "school-sms",
    "icloud",
    "audit",
    "restore",
    "manual-device",
    "build-archive",
    "community-writes",
}
BUILD_HOSTS = {
    "all",
    "modules",
    "catalyst",
}
VERIFY_GROUPS = (
    "modules",
    "all",
    "catalyst",
    "ui",
    "network",
    "community-writes",
    "ddl",
    "icloud",
    "build-archive",
    "audit",
)
DEFAULT_VERIFY_GROUPS = tuple(group for group in VERIFY_GROUPS if group != "ddl")
REVIEW_JOB_NAMES = {
    "Static audit (Apple toolchain)",
    "Release app and extension builds",
    "Mac Catalyst behavior tests",
    "iOS Simulator behavior tests",
}


def workflow_timeout_seconds(groups: tuple[str, ...]) -> int:
    if not groups or any(group not in VERIFY_GROUPS for group in groups):
        raise ValueError("聚合工作流需要有效的验证组。")
    if set(groups) == {"ui"}:
        return UI_WORKFLOW_TIMEOUT_SECONDS
    return (
        sum(UI_WORKFLOW_TIMEOUT_SECONDS if group == "ui" else 45 * 60 for group in set(groups))
        + 5 * 60
    )


def workflow_conditions(group: str) -> tuple[str, ...]:
    group = group.removeprefix("build-")
    if group in {
        "modules",
        "all",
        "catalyst",
        "schedule",
        "infrastructure",
        "login",
        "extensions",
        "ui",
        "icloud",
        "icloud-smoke",
        "icloud-cleanup",
        "network-smoke",
        *NETWORK_GROUPS,
    }:
        return ("DEBUG",)
    return ()


APP_COVERAGE_FLOOR = 35
MODULE_COVERAGE_FLOORS = {
    "ClientCore": 63,
    "CommunityCore": 87,
    "CommunityPersistence": 98,
    "CommunityTransport": 82,
    "CommunityUI": 100,
    "CourseFeature": 65,
    "DesignSystemKit": 86,
    "GalleryFeature": 76,
    "MapFeature": 34,
    "MediaKit": 100,
    "MineFeature": 82,
    "PaperFeature": 81,
    "ScheduleContracts": 87,
    "ScheduleDomain": 75,
    "ScheduleFeature": 52,
    "ScheduleInfrastructure": 62,
    "SchedulePersistence": 77,
    "SchedulePorts": 35,
    "ScheduleSharedStore": 97,
    "ScheduleSync": 77,
    "ScorePorts": 96,
    "ScoreDomain": 92,
    "ScoreFeature": 74,
    "ScoreInfrastructure": 76,
    "StorageCore": 87,
    "TransportCore": 77,
}
IOS_MODULE_COVERAGE_FLOORS = {
    "ClientCore": 48,
    "CommunityCore": 47,
    "CommunityPersistence": 67,
    "CommunityTransport": 67,
    "CommunityUI": 6,
    "CourseFeature": 8,
    "DesignSystemKit": 44,
    "GalleryFeature": 14,
    "MapFeature": 21,
    "MediaKit": 53,
    "MineFeature": 25,
    "PaperFeature": 36,
    "ScheduleActivityContracts": 100,
    "ScheduleContracts": 88,
    "ScheduleDomain": 79,
    "ScheduleFeature": 30,
    "ScheduleInfrastructure": 26,
    "SchedulePersistence": 27,
    "SchedulePorts": 64,
    "ScheduleSharedStore": 52,
    "ScheduleSync": 5,
    "ScorePorts": 45,
    "ScoreDomain": 45,
    "ScoreFeature": 7,
    "ScoreInfrastructure": 31,
    "StorageCore": 75,
    "TransportCore": 77,
}
UI_PRODUCTION_MODULES = frozenset(
    {
        "CommunityUI",
        "CourseFeature",
        "DesignSystemKit",
        "GalleryFeature",
        "MapFeature",
        "MediaKit",
        "MineFeature",
        "PaperFeature",
        "ScheduleFeature",
        "ScoreFeature",
    }
)


def coverage_registry_findings(modules: set[str], ui_modules: set[str] | None = None) -> list[str]:
    errors = []
    if UI_PRODUCTION_MODULES - modules:
        errors.append(f"UI 覆盖率登记需要匹配生产模块：{sorted(UI_PRODUCTION_MODULES - modules)}")
    if ui_modules is not None and ui_modules != UI_PRODUCTION_MODULES:
        errors.append(
            (
                f"UI 覆盖率登记需要匹配 SwiftUI 生产模块：新增 "
                f"{sorted(ui_modules - UI_PRODUCTION_MODULES)}"
                f"；清理 "
                f"{sorted(UI_PRODUCTION_MODULES - ui_modules)}"
            )
        )
    for platform, floors, expected in (
        ("macOS", MODULE_COVERAGE_FLOORS, modules - {"ScheduleActivityContracts"}),
        ("iOS", IOS_MODULE_COVERAGE_FLOORS, modules),
    ):
        if set(floors) != expected:
            errors.append(
                (
                    f"{platform}"
                    f" 模块覆盖率登记需要匹配生产模块：新增 "
                    f"{sorted(expected - floors.keys())}"
                    f"；清理 "
                    f"{sorted(floors.keys() - expected)}"
                )
            )
    return errors


# Declarative network verification routing:
#   owner -> (default_target, {method_name: override_target})
# Targets are either an automated group name (e.g. "network", "community-writes")
# or a manual (check, scenario) pair. Parameter types are inferred from Swift AST.
SERVICE_CAPABILITY_RULES: dict[
    str, tuple[str | tuple[str, str], dict[str, str | tuple[str, str]]]
] = {
    "MediaKit.MediaEnvironment": ("network", {"verifyRemoteImage": "network"}),
    "MediaKit.CachedRemoteImageLoader": ("network", {}),
    "MediaKit.CachedRemoteImageStore": ("network", {}),
    "ScoreInfrastructure.NativeSchoolScoreReader": ("network", {"fetch": "network"}),
    "ScoreInfrastructure.ScoreService": ("network", {}),
    "ClientCore.NativeSchoolAuthenticator": (
        ("first-login", "registered-account"),
        {
            "authenticate": ("first-login", "registered-account"),
            "verifyIdentity": ("first-login", "registered-account"),
        },
    ),
    "BIT101-iOS.AppNativeSchoolAuthentication": (
        ("first-login", "registered-account"),
        {"verifyIdentity": ("first-login", "registered-account")},
    ),
    "BIT101-iOS.BIT101APIClient": (
        ("first-login", "registered-account"),
        {
            "fetchSchoolLoginPage": ("first-login", "registered-account"),
            "loginSchool": ("first-login", "registered-account"),
            "webVPNVerifyInit": ("first-login", "registered-account"),
            "webVPNVerify": ("first-login", "registered-account"),
            "loginCommunity": ("first-login", "registered-account"),
            "register": ("first-login", "new-account-registration"),
            "mailVerify": ("first-login", "new-account-registration"),
            "checkBIT101Login": ("account-lifecycle", "sign-in-a"),
        },
    ),
    "BIT101-iOS.FeedbackSubmissionClient": (
        ("feedback-delivery", "delivery"),
        {"submit": ("feedback-delivery", "delivery")},
    ),
    "BIT101-iOS.NetworkDiagnosisRunner": (
        ("web-interactions", "network-diagnosis"),
        {"run": ("web-interactions", "network-diagnosis")},
    ),
    "BIT101-iOS.AppUpdatePromptCoordinator": (
        ("web-interactions", "update-launch"),
        {
            "noticeToPresentAtLaunch": ("web-interactions", "update-launch"),
            "checkManually": ("web-interactions", "update-manual"),
        },
    ),
    "BIT101-iOS.AppUpdateChecker": (
        ("web-interactions", "update-launch"),
        {
            "releaseToPresentAtLaunch": ("web-interactions", "update-launch"),
            "checkManually": ("web-interactions", "update-manual"),
        },
    ),
    "BIT101-iOS.EmergencyUpdateChecker": (
        ("web-interactions", "update-launch"),
        {"noticeToPresentAtLaunch": ("web-interactions", "update-launch")},
    ),
    "BIT101-iOS.LoginService": (
        "network",
        {
            "login": ("first-login", "registered-account"),
            "sendRegistrationEmail": ("first-login", "new-account-registration"),
            "verifyRegistration": ("first-login", "new-account-registration"),
            "registerAccount": ("first-login", "new-account-registration"),
            "renewCommunitySession": ("account-lifecycle", "refresh-credentials-a"),
            "recoverCommunitySession": ("account-lifecycle", "refresh-credentials-a"),
        },
    ),
    "BIT101-iOS.SettingsNetworkService": (
        ("profile-writes", "restore-profile"),
        {
            "fetchMyInfo": ("profile-writes", "restore-profile"),
            "updateUser": ("profile-writes", "nickname-save"),
            "uploadAvatar": ("profile-writes", "avatar-bind"),
            "checkLogin": ("account-lifecycle", "sign-in-b"),
        },
    ),
    "GalleryFeature.GalleryWebCoordinator": (
        ("web-interactions", "gallery-login"),
        {
            "webView": ("web-interactions", "gallery-login"),
            "webViewWebContentProcessDidTerminate": ("web-interactions", "gallery-login"),
            "synchronizeCredentials": ("web-interactions", "gallery-sign-out"),
        },
    ),
    "GalleryFeature.GalleryDependencies": (
        ("web-interactions", "gallery-login"),
        {
            "prepareWebContent": ("web-interactions", "gallery-account-switch"),
            "attachPreparedWebContent": ("web-interactions", "gallery-login"),
        },
    ),
    "GalleryFeature.GalleryWebContainer": (
        ("web-interactions", "gallery-login"),
        {"update": ("web-interactions", "gallery-login")},
    ),
    "GalleryFeature.GalleryWebPreparationHost": (
        ("web-interactions", "gallery-login"),
        {
            "makeUIView": ("web-interactions", "gallery-login"),
            "updateUIView": ("web-interactions", "gallery-account-switch"),
        },
    ),
    "GalleryFeature@Modules/GalleryFeature/Sources/GalleryRootView.swift.GalleryWebView": (
        ("web-interactions", "gallery-login"),
        {"updateUIView": ("web-interactions", "gallery-login")},
    ),
    "CourseFeature.CourseService": (
        "network",
        {"like": "community-writes", "createComment": "community-writes"},
    ),
    "GalleryFeature.GalleryService": (
        "network",
        {
            "setSubscription": "community-writes",
            "uploadImage": "community-writes",
            "createPoster": "community-writes",
            "deletePoster": "community-writes",
            "updatePoster": "community-writes",
            "report": ("gallery-report", "submit-and-confirm"),
            "fetchRawComments": "community-writes",
            "like": "community-writes",
            "createComment": "community-writes",
            "uploadCommentImage": "community-writes",
            "deleteComment": "community-writes",
            "fetchMessages": ("message-read", "first-open"),
        },
    ),
    "MineFeature.MineService": ("network", {"followUser": "community-writes"}),
    "PaperFeature.PaperService": (
        "network",
        {
            "likePaper": "community-writes",
            "sendLike": "community-writes",
            "createComment": "community-writes",
            "createPaper": "community-writes",
            "updatePaper": "community-writes",
            "deletePaper": "community-writes",
        },
    ),
    "ScheduleInfrastructure.ScheduleService": (
        "network",
        {
            "finishSchoolAuth": ("web-interactions", "school-sms"),
            "submitTeachingCode": ("web-interactions", "school-sms"),
            "syncDDLEvents": ("web-interactions", "school-calendar"),
            "refreshLexueCalendarURL": ("web-interactions", "school-calendar"),
        },
    ),
}

# Non-exported, delegated, or WKWebView entrypoints without direct HTTPTransport calls.
EXPLICIT_CAPABILITY_METHODS: dict[str, frozenset[str]] = {
    "MediaKit.CachedRemoteImageLoader": frozenset({"load"}),
    "MediaKit.CachedRemoteImageStore": frozenset({"image", "loadImage"}),
    "ScoreInfrastructure.NativeSchoolScoreReader": frozenset({"fetch"}),
    ("BIT101-iOS.BIT101APIClient"): frozenset(
        SERVICE_CAPABILITY_RULES[("BIT101-iOS.BIT101APIClient")][1]
    ),
    "BIT101-iOS.SettingsNetworkService": frozenset({"checkLogin"}),
    "PaperFeature.PaperService": frozenset({"fetchPaper", "fetchPreviewMetadata"}),
    "GalleryFeature.GalleryWebCoordinator": frozenset(
        SERVICE_CAPABILITY_RULES["GalleryFeature.GalleryWebCoordinator"][1]
    ),
    "GalleryFeature.GalleryDependencies": frozenset(
        SERVICE_CAPABILITY_RULES["GalleryFeature.GalleryDependencies"][1]
    ),
    "GalleryFeature.GalleryWebContainer": frozenset({"update"}),
    "GalleryFeature.GalleryWebPreparationHost": frozenset({"makeUIView", "updateUIView"}),
    "GalleryFeature@Modules/GalleryFeature/Sources/GalleryRootView.swift.GalleryWebView": frozenset(
        {"updateUIView"}
    ),
}


def resolve_capability_target(owner: str, method_name: str) -> tuple[str, str | None]:
    default_target, overrides = SERVICE_CAPABILITY_RULES[owner]
    target = overrides.get(method_name, default_target)
    return target if isinstance(target, tuple) else (target, None)


def owner_capability_routes(owner: str) -> set[str]:
    default_target, overrides = SERVICE_CAPABILITY_RULES[owner]
    targets = [default_target, *overrides.values()]
    return {target[0] if isinstance(target, tuple) else target for target in targets}


def manual_capabilities(check: str, scenario: str) -> set[str]:
    return {
        f"{owner}.{method}"
        for owner, (_, overrides) in SERVICE_CAPABILITY_RULES.items()
        for method, target in overrides.items()
        if isinstance(target, tuple) and target == (check, scenario)
    }
