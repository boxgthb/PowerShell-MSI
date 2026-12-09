# PowerShell MSI

本仓库提供两种 Windows MSI 构建流程：从 Microsoft 官方 MSIX 提取程序文件后打包，以及从 PowerShell 源码编译后打包。MSI 是社区构建，安装包本身没有 Microsoft 签名。

## 从官方 MSIX 构建 MSI

GitHub Actions：打开 `Actions` → `Official MSIX to MSI` → `Run workflow`。

- `version` 可留空以使用最新稳定版，也可填写版本号，例如 `7.7.1` 或 `7.7.1-rc.1`。
- `bundle_url` 可留空；需要指定时，只接受 PowerShell 官方 Release 的规范 `.msixbundle` URL，并且必须与 `version` 一致。
- 默认只勾选 `win_x64`。`win_x86` 和 `win_arm64` 默认关闭；可以同时选择多个架构。
- 工作流先固定官方版本、MSIX bundle 的 SHA-256 和提交，再并行构建选中的架构。若任一架构失败，发布步骤不会运行。

发布包含每个架构的 `PowerShell-<version>-win-<arch>.msi`、以架构名开头的官方来源/签名/文件清单、汇总后的 `provenance.json` 和 `package-checks.json`、`Build-Msi.ps1` 以及 `SHA256SUMS`。每个 MSI 都会检查产品版本、架构、升级码、文件表和从 MSI CAB 解出的每个文件 SHA-256。Windows 构建阶段验证每个 EXE/DLL 的 Microsoft Authenticode 签名；发布阶段重新核对产物 SHA-256、官方来源、完整签名记录和文件清单。

### 单文件本地构建

只需下载一个脚本；它会从官方 GitHub、PowerShell 源码仓库和 Azure DevOps 下载经过 SHA-256 固定的 MSIX、WiX 工具及模板资源。无需克隆本仓库、安装 .NET SDK 或预装 WiX。

```powershell
Invoke-WebRequest `
  -Uri 'https://raw.githubusercontent.com/boxgthb/PowerShell-MSI/master/tools/msi-build/Build-Msi.ps1' `
  -OutFile .\Build-Msi.ps1

# 最新稳定版 x64
.\Build-Msi.ps1

# 指定版本并构建全部架构
.\Build-Msi.ps1 -Version 7.7.1 -Architecture x64,x86,arm64 -OutputDirectory .\msi
```

也可在项目 GitHub Release 中单独下载 `Build-Msi.ps1`，从而使用与该版本 MSI 一起发布的构建脚本。

要求：Windows PowerShell 5.1 或 PowerShell 7、可访问 GitHub 与 `pkgs.dev.azure.com` 的网络连接，以及足够的临时磁盘空间。MSI 构建本身不需要管理员权限；安装 MSI 时再按安装位置和系统策略决定是否需要提升权限。默认下载缓存位于系统临时目录下的 `powershell-msi-cache`。

参数：

- `-Version`：指定稳定版、预览版或 RC 版本；省略时使用最新稳定版。
- `-BundleURL`：指定规范官方 `.msixbundle` URL；与 `-Version` 同时传入时，两者须一致。
- `-Architecture`：一个或多个 `x64`、`x86`、`arm64`；默认为 `x64`。
- `-OutputDirectory`：输出目录，默认为当前目录下的 `artifacts`。每个架构输出到 `win-<arch>` 子目录。
- `-CacheDirectory`：官方 bundle、校验清单、WiX 包和固定版本上游模板的缓存目录。

相对路径按当前 PowerShell 文件系统位置解析。工作目录空间不足时，可将输出和缓存都指向其他磁盘。脚本输出的文件会保留，临时解包及 WiX 工作目录在构建结束后清理。

脚本保留 MSIX 中的程序及本地化内容，移除仅供 MSIX 部署使用的清单、签名、资源包索引和商店图片，并加入固定版本模板中的 MSI 图标。脚本核对整个 bundle 和各构建工具的 SHA-256，检查目标 PE 架构与版本，验证所有 EXE/DLL 的 Microsoft 签名，确保官方文件未被改写，并逐一比对 MSI 文件表和 MSI 内嵌文件内容。

这里的 MSI 模板来源是 Microsoft 维护的 PowerShell 仓库 [`PowerShell/PowerShell`](https://github.com/PowerShell/PowerShell)，固定在提交 [`16ac95d24d87c61a5d8300dae2d0619db06c555c`](https://github.com/PowerShell/PowerShell/commit/16ac95d24d87c61a5d8300dae2d0619db06c555c)，文件为 `assets/wix/Product.wxs`；构建脚本还从同一仓库提交获取 WiX 图片、图标和 `LICENSE.txt`，并逐个校验 SHA-256。这里的“上游”专指这个 PowerShell 官方源码仓库。

该模板原有的 per-machine 开始菜单快捷方式会触发 WiX ICE57；其 MajorUpgrade 设定会触发 ICE61。构建只跳过这两项检查，其他 WiX MSI 验证保持开启。模板中的 Microsoft Update 集成会在编译前移除，并由检查确认未进入产物。

## 从源码构建 MSI

GitHub Actions：打开 `Actions` → `Source build to MSI` → `Run workflow`。

`tag` 可留空以选择本仓库最新支持的源码标签。工作流固定源码提交，安装该提交要求的 .NET SDK，编译 Windows x64 PowerShell，并调用共享 WiX 打包器。该流程需要 .NET SDK；源码构建出的二进制不具备官方发行版的 Microsoft 签名，因此不会套用官方 MSIX 流程的签名要求。

Release 提供 `PowerShell-<version>-win-x64.msi`、`SHA256SUMS`、`provenance.json`、`package-checks.json`、`payload-sha256.json`、`msi-files-sha256.json`、`windows-bom.json` 和 `source-build.json`。源码 MSI 同样逐项核对 MSI 文件表和内嵌文件 SHA-256。
