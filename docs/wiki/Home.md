# TokenStatMenu 文档中心

**简体中文** | [English](#documentation-hub-english)

[项目首页](../../README.md) · [下载](https://github.com/Tupig/TokenStatMenu/releases) · [问题反馈](https://github.com/Tupig/TokenStatMenu/issues)

TokenStatMenu 在菜单栏、面板和小组件中展示 Seasun Token Hub 额度。仅支持 Apple Silicon（M 系列）。普通使用只需先登录 Hub，无需填写接口或密钥。

## 快速开始

在 [GitHub Releases](https://github.com/Tupig/TokenStatMenu/releases) 下载适用的 App ZIP，用 `SHA256SUMS` 核对资产。安装前先看签名和小组件授权说明。详情见[安装与使用](安装与使用.md)。

## 文档导航

| 使用者 | 内容 |
| --- | --- |
| [安装与使用](安装与使用.md) | 安装、更新、卸载、偏好与小组件 |
| [统计口径](统计口径.md) | 金额、百分比、本地 Token、速度与未知值 |
| [常见问题](常见问题.md) | 无数据、不同步、签名与多副本排查 |

| 开发者 | 内容 |
| --- | --- |
| [编译指南](编译指南.md) | SwiftPM、Xcode、签名与 arm64 发布 |
| [命令行参数](命令行参数.md) | App 参数、脚本模式和环境变量 |
| [测试指南](测试指南.md) | 回归、图像基线、安装与升级验证 |
| [CI/CD](CI-CD.md) | 无签名构建、GitHub Release  |
| [贡献指南](贡献指南.md) | 修改流程、双语文档与隐私要求 |

日常入口为根 README 与 `docs/wiki/`；`Sources/`、`Tests/`、`Resources/` 和 `script/` 保留各自约定，`dist/` 中活动 App 和预览保留。清理历史派生资料前，应先建立可恢复归档、校验内容并记录恢复方法；忽略文件不能依靠 Git 自动恢复。每页先中文、后英文。数字和命令以源码为准；当前发布版本以 Releases 为准。

---

# Documentation Hub (English)

[简体中文](#tokenstatmenu-文档中心) | **English**

[Project](../../README.md#tokenstatmenu-english) · [Downloads](https://github.com/Tupig/TokenStatMenu/releases) · [Issues](https://github.com/Tupig/TokenStatMenu/issues)

TokenStatMenu shows Seasun Token Hub quotas in the menu bar, panel and widget. Apple Silicon (M-series) only. Sign in to Hub first; no endpoint or API Key entry is needed.

## Quick Start

Download a suitable App ZIP from [GitHub Releases](https://github.com/Tupig/TokenStatMenu/releases) and verify it using `SHA256SUMS`. Read the signing and widget authorization notes before installation. See [Installation](安装与使用.md#installation-and-usage-english).

## Documentation

| For Users | Contents |
| --- | --- |
| [Installation and Usage](安装与使用.md#installation-and-usage-english) | Install, upgrade, uninstall, preferences and widget |
| [Metric Definitions](统计口径.md#metric-definitions-english) | Amounts, percentages, local Tokens, rates and unknown values |
| [FAQ](常见问题.md#faq-english) | Missing data, stale widgets, signing and duplicate copies |

| For Developers | Contents |
| --- | --- |
| [Build Guide](编译指南.md#build-guide-english) | SwiftPM, Xcode, signing and arm64 releases |
| [CLI Options](命令行参数.md#cli-options-english) | App arguments, script modes and environment |
| [Testing Guide](测试指南.md#testing-guide-english) | Regressions, image references, install and upgrade checks |
| [CI/CD](CI-CD.md#cicd-english) | Unsigned build, GitHub Release |
| [Contributing](贡献指南.md#contributing-english) | Workflow, bilingual docs and privacy |

The root README and `docs/wiki/` are the daily documentation entry points. `Sources/`, `Tests/`, `Resources/` and `script/` retain their existing roles; the active App and previews under `dist/` are retained. Before cleaning historical derivatives, create a recoverable archive, verify its contents and document recovery; Git cannot automatically restore ignored files. Each page has Chinese first and English second. Source code defines behavior; Releases identify what is publicly available.
