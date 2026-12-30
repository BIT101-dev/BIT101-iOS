# BIT101-iOS 模块架构

从应用壳层到业务域与共享基础层的模块总览。实线表示直接模块依赖，虚线表示运行时注入或扩展共享。

# 应用入口与壳层 {blue}

## BIT101-iOS {blue}
主应用壳层，承载标签栏导航、设置、登录恢复与依赖注入。
- BIT101-iOS/Shell/ - 应用壳层、引导与更新弹窗
- BIT101-iOS/Settings/ - 账号偏好与存储状态
- BIT101-iOS/Bootstrap/ - 服务装配与依赖注入
- → ScheduleFeature : 日程标签页
- → ScoreFeature : 成绩标签页
- → GalleryFeature : 话廊标签页
- → PaperFeature : 文章浏览
- → CourseFeature : 课程评价
- → MineFeature : 我的标签页
- → MapFeature : 校园地图
- ⇢ ScheduleInfrastructure : 注入课表与考试服务
- ⇢ ScoreInfrastructure : 注入成绩与评教服务
- ⇢ CommunityPersistence : 注入社区本地存储
- ⇢ ScheduleSync : 启动 iCloud 同步

# 日程与课表域 {green}

## ScheduleFeature {green}
周课表、日视图、考试安排、空教室查询与桌面组件入口。
- Sources/Views/ - 周视图、列表与空教室界面
- Sources/ViewModels/ - 课表同步与筛选状态
- → ScheduleDomain : 课表领域服务
- → ScheduleModels : 课表数据模型
- → ClientCore : 学校认证
- → DesignSystemKit : 共享组件
- → MediaKit : 媒体工具
- → StorageCore : 本地存储
- → TransportCore : 网络传输

## ScheduleDomain {green}
课表归一化、学期校验、时间槽计算与离线缓存管理。
- Sources/ - 课表解析、校验与状态模型
- → ScheduleModels : 核心结构定义
- → ClientCore : 统一身份认证
- → StorageCore : 缓存持久化

## ScheduleInfrastructure {green}
教务课表、考试安排、空教室与校历的原生网络抓取客户端。
- Sources/ - 教务课表与考试抓取
- → ScheduleDomain : 领域协议实现
- → ScheduleModels : 模型转换
- → ClientCore : 学校会话认证
- → StorageCore : 快照存取
- → TransportCore : HTTP 客户端

## ScheduleSync {green}
iCloud 跨设备课表与自定义日程同步引擎。
- Sources/ - CloudKit 同步与冲突合并
- → ScheduleDomain : 领域同步接口
- → StorageCore : 本地状态存储
- → TransportCore : 网络可达性

## ScheduleModels {green}
课程、考试、时间表与学期元数据的纯值类型定义。
- Sources/ - 跨端共享值类型

## ScheduleSharedStore {green}
主应用与桌面小组件、灵动岛之间共享的 App Group 课表存储。
- Sources/ - 跨进程快照读写
- → ScheduleModels : 课表快照模型
- → StorageCore : 原子文件存储

## ScheduleActivityModels {green}
灵动岛与实时活动（ActivityKit）的状态属性定义。
- Sources/ - Live Activity 属性模型

# 成绩与评教域 {orange}

## ScoreFeature {orange}
成绩列表、GPA 统计、实验分项、可信成绩单与课程评教抽屉。
- Sources/ScoreRootView.swift - 成绩主界面与导航
- Sources/ScoreViewModels.swift - 刷新、筛选与评教流程
- Sources/TrustedTranscriptViewModel.swift - 可信成绩单申请
- Sources/TeachingEvaluationSheet.swift - 一键课程评教抽屉
- → ScoreDomain : 成绩领域协议
- → ClientCore : 学校会话认证
- → DesignSystemKit : 共享组件与打星
- → MediaKit : 成绩单图片预览
- → StorageCore : 成绩缓存
- → TransportCore : 网络层

## ScoreInfrastructure {orange}
教务成绩、实验成绩、可信成绩单与在线评教的原生抓取客户端。
- Sources/ScoreService.swift - 成绩与成绩单统一服务
- Sources/NativeSchoolScores.swift - 教务成绩与实验分项解析
- Sources/TeachingEvaluationService.swift - 评教列表与问卷提交
- → ScoreDomain : 实现成绩与评教协议
- → ClientCore : 统一认证与会话
- → StorageCore : 会话隔离
- → TransportCore : 原生 HTTP 与证书信任

## ScoreDomain {orange}
成绩行、GPA 计算、评教条目与服务协议定义。
- Sources/ScoreServicing.swift - 成绩与评教服务协议
- Sources/TeachingEvaluationModels.swift - 评教条目与草稿模型
- → ClientCore : 认证挑战类型
- → StorageCore : 会话标识
- → TransportCore : 错误与传输类型

# 校园社区与地图域 {purple}

## GalleryFeature {purple}
话廊帖子列表、详情、发帖、评论与图片互动界面。
- Sources/ - 帖子流、编辑器与评论交互
- → CommunityCore : 社区核心模型
- → CommunityTransport : 社区接口请求
- → CommunityUI : 社区通用视图
- → DesignSystemKit : 设计系统
- → MediaKit : 图片加载与预览
- → TransportCore : 网络基础

## PaperFeature {purple}
校园文章阅读、收藏、评论与排序浏览界面。
- Sources/ - 文章详情与评论列表
- → CommunityCore : 社区核心模型
- → CommunityTransport : 文章接口请求
- → CommunityUI : 社区通用视图
- → DesignSystemKit : 设计系统
- → MediaKit : 富文本图片预览
- → TransportCore : 网络基础

## CourseFeature {purple}
选课查询、课程详情、打星评价与评论删除界面。
- Sources/ - 课程搜索与评价交互
- → CommunityCore : 课程与评价模型
- → CommunityTransport : 评价接口请求
- → CommunityUI : 社区通用视图
- → DesignSystemKit : 共享打星组件
- → MediaKit : 媒体预览
- → TransportCore : 网络基础

## MineFeature {purple}
个人主页、账号信息、通知与个人历史记录。
- Sources/ - 个人中心与账号管理
- → CommunityCore : 用户与会话模型
- → CommunityTransport : 个人接口请求
- → CommunityUI : 社区通用视图
- → DesignSystemKit : 设计系统
- → MediaKit : 头像与图片
- → TransportCore : 网络基础

## MapFeature {purple}
良乡与中关村校园地图、教学楼定位与上课地点跳转。
- Sources/ - 校园地图与地点检索
- → ScheduleModels : 课程地点关联
- → DesignSystemKit : 共享样式
- → TransportCore : 网络基础

## CommunityUI {purple}
社区模块共用的评论区、标签、作者栏与反馈交互组件。
- Sources/ - 社区可复用界面组件
- → CommunityCore : 展示模型
- → DesignSystemKit : 基础视觉规范
- → MediaKit : 图片与缩略图
- → TransportCore : 链接处理

## CommunityCore {purple}
社区账号、帖子、文章、课程与评论的领域模型及状态定义。
- Sources/ - 社区实体与错误模型
- → StorageCore : 社区缓存键与会话

## CommunityPersistence {purple}
社区草稿、已读状态与本地缓存的持久化存储。
- Sources/ - 本地数据库与缓存管理
- → CommunityCore : 持久化模型
- → StorageCore : 底层存储引擎

## CommunityTransport {purple}
BIT101 社区后端 REST API 请求封装与鉴权刷新。
- Sources/ - 社区 HTTP 客户端
- → TransportCore : 底层网络栈

# 共享基础与视觉套件 {teal}

## DesignSystemKit {teal}
全应用统一的颜色、字体、列表卡片、空态/错误态与星级组件。
- Sources/ - 视觉规范与通用 SwiftUI 组件

## MediaKit {teal}
有界静态图解码、磁盘图片缓存、全屏图片预览与分享。
- Sources/ - 图片解码、缓存与查看器
- → DesignSystemKit : 预览界面样式
- → StorageCore : 磁盘缓存目录
- → TransportCore : 图片下载客户端

## ClientCore {teal}
北理工统一身份认证（SSO）、WebVPN 隧道与短信/图形验证码流程。
- Sources/Client/NativeSchoolAuthentication.swift - 校内单点登录与拦截识别
- → TransportCore : HTTP、Cookie 与重定向控制

## TransportCore {teal}
安全 URL 构造、表单编码、HTTP 客户端与限定证书信任处理。
- Sources/SecureURLTransport.swift - 原生会话与 TLS 校验
- Sources/AppURL.swift - URL 校验与表单编码

## StorageCore {teal}
按账号隔离的本地缓存会话、原子文件读写与恢复机制。
- Sources/ - 账号存储会话与持久化基础
