#!/usr/bin/env python3
"""Check package records and generate notes/assets for the current build mode."""
import argparse
import hashlib
import json
import os
import re
import shutil
from pathlib import Path


def prepare_official_msix(directory: Path, environment):
    def require(condition, message):
        if not condition:
            raise ValueError(message)

    def digest(path):
        with path.open("rb") as stream:
            return hashlib.file_digest(stream, "sha256").hexdigest()

    def load(folder, name):
        return json.loads((folder / name).read_text(encoding="utf-8-sig"))

    def inventory(items, label):
        require(isinstance(items, list) and items, f"Empty {label} inventory")
        result = {}
        for item in items:
            path = item.get("Path", "")
            require(isinstance(path, str) and path and "\\" not in path and not path.startswith("/") and ":" not in path and all(part not in {"", ".", ".."} for part in path.split("/")), f"Invalid {label} path")
            key = path.casefold()
            require(key not in result and re.fullmatch(r"[0-9a-f]{64}", item.get("SHA256", "")) and isinstance(item.get("Size"), int) and item["Size"] >= 0, f"Invalid or duplicate {label} entry")
            result[key] = item
        return result

    tag = environment["VERSION_TAG"]
    require(re.fullmatch(r"v\d+\.\d+\.\d+(?:-(?:preview|rc)\.\d+)?", tag), "Unsupported version tag")
    version = tag[1:]
    product_version = version.split("-")[0] + "." + (version.rsplit(".", 1)[-1] if "-" in version else "0")
    require(environment.get("PACKAGING_MODE") == "OfficialMSIX", "Packaging mode mismatch")
    require(re.fullmatch(r"[0-9a-f]{40}", environment.get("AUTOMATION_COMMIT", "")), "Invalid automation commit")
    require(environment.get("BUILT_COMMIT") == environment["AUTOMATION_COMMIT"], "Official payload must use the resolved automation commit")
    expected_architectures = environment.get("BUILD_ARCHITECTURES", "").split(",")
    require(expected_architectures and all(a in {"x64", "x86", "arm64"} for a in expected_architectures), "Invalid architecture selection")
    require(len(set(expected_architectures)) == len(expected_architectures), "Duplicate architecture selection")
    records = {"provenance.json", "package-checks.json", "official-msix.json", "official-files-sha256.json", "official-signatures.json", "msix-packaging-files.json", "payload-sha256.json", "msi-files-sha256.json", "windows-bom.json"}
    aggregate = {name: [] for name in ("official-files-sha256.json", "official-signatures.json", "msix-packaging-files.json", "payload-sha256.json", "msi-files-sha256.json", "windows-bom.json")}
    packages, copies = {}, {}
    common_selection = None
    official_url = f"https://github.com/PowerShell/PowerShell/releases/download/{tag}/PowerShell-{version}.msixbundle"
    repository = environment.get("GH_REPO", environment.get("GITHUB_REPOSITORY", ""))
    # The download action flattens a single match even with merge-multiple: false.
    # Multiple matches have one directory per artifact. Ignore generated root summaries on reruns.
    provenance_paths = sorted(directory.glob("*/provenance.json"))
    root_provenance = directory / "provenance.json"
    flat_package = None
    if root_provenance.is_file() and "Architecture" in load(directory, "provenance.json"):
        provenance_paths.append(root_provenance)
        flat_package = directory
    for provenance_path in provenance_paths:
        folder = provenance_path.parent
        p = load(folder, "provenance.json")
        arch = p.get("Architecture")
        require(arch in expected_architectures and arch not in packages, "Unexpected or duplicate architecture package")
        require(p.get("Tag") == tag and p.get("Version") == version and p.get("PackagingMode") == "OfficialMSIX", f"Package selection mismatch: {arch}")
        require(p.get("AutomationCommit") == p.get("SourceCommit") == environment["AUTOMATION_COMMIT"] and p.get("SourceRepository") == repository, f"Automation origin mismatch: {arch}")
        require(p.get("OnlineUpdateIntegration") is False and p.get("MicrosoftSignedInstaller") is False and p.get("OriginalFilesPreserved") is True, f"Unexpected installer provenance: {arch}")
        checks, selection = load(folder, "package-checks.json"), load(folder, "official-msix.json")
        originals, signatures = load(folder, "official-files-sha256.json"), load(folder, "official-signatures.json")
        payload, msi_files, bom = load(folder, "payload-sha256.json"), load(folder, "msi-files-sha256.json"), load(folder, "windows-bom.json")
        bundle = selection["Bundle"]
        require(selection.get("VersionTag") == tag and selection.get("Version") == version and selection.get("AutomationCommit") == environment["AUTOMATION_COMMIT"] and selection.get("PrivateTagCommitAtStart") == environment["TAG_COMMIT_AT_START"], f"Official bundle selection mismatch: {arch}")
        require(bundle.get("Name") == f"PowerShell-{version}.msixbundle" and bundle.get("URL") == p.get("OfficialBundleURL") == official_url and isinstance(bundle.get("Size"), int) and bundle["Size"] > 0, f"Official bundle origin mismatch: {arch}")
        require(re.fullmatch(r"[0-9a-f]{64}", bundle.get("SHA256", "")) and p.get("OfficialBundleSHA256") == bundle["SHA256"] and re.fullmatch(r"[0-9a-f]{40}", bundle.get("OfficialCommit", "")) and p.get("OfficialReleaseCommit") == bundle["OfficialCommit"], f"Official bundle digest/commit mismatch: {arch}")
        require(bundle.get("HashManifestURL") == f"https://github.com/PowerShell/PowerShell/releases/download/{tag}/hashes.sha256" and re.fullmatch(r"[0-9a-f]{64}", bundle.get("HashManifestSHA256", "")), f"Official checksum origin mismatch: {arch}")
        require(not bundle.get("GitHubAssetDigest") or bundle["GitHubAssetDigest"] == f"sha256:{bundle['SHA256']}", f"Official GitHub asset digest mismatch: {arch}")
        if common_selection is None:
            common_selection = selection
        else:
            require(selection == common_selection, "Architecture jobs used different official selections")
        expected_name = f"PowerShell-{version}-win-{arch}.msi"
        require(p.get("MsiFile") == checks.get("MsiFile") == expected_name and (folder / expected_name).is_file(), f"MSI filename mismatch: {arch}")
        msi_hash = digest(folder / expected_name)
        require(msi_hash == p.get("MsiSHA256") == checks.get("MsiSHA256"), f"MSI hash mismatch: {arch}")
        require(checks.get("Architecture") == arch and checks.get("MsiFileCount") == checks.get("PayloadFiles") == p.get("PayloadFiles") == len(payload) == len(msi_files) == len(bom), f"MSI inventory count mismatch: {arch}")
        template_arch = {"x64": "x64", "x86": "Intel", "arm64": "Arm64"}[arch]
        require(checks.get("MsiTemplate", "").split(";")[0].lower() == template_arch.lower(), f"Wrong MSI architecture: {arch}")
        require(checks.get("MsiProductVersion") == p.get("MsiProductVersion") == product_version and re.fullmatch(r"\{[0-9A-Fa-f]{8}(?:-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}\}", checks.get("MsiProductCode", "")), f"MSI ProductVersion/ProductCode mismatch: {arch}")
        upgrade = {"x64": "{31AB5147-9A97-4452-8443-D9709F0516E1}", "x86": "{1D00683B-0F84-4DB8-A64F-2F98AD42FE06}", "arm64": "{75C68AB2-09D8-46B8-B697-D829BDD4C94F}"}[arch]
        if "-" in version:
            upgrade = {"x64": "{39243D76-ADAF-42B1-94FB-16ECF83237C8}", "x86": "{86ABCFBD-1CCC-4A88-B8B2-0FACFDE29094}", "arm64": "{F064CF16-97B7-4550-B392-CE0F4A6823A3}"}[arch]
        require(checks.get("MsiUpgradeCode", "").upper() == upgrade, f"MSI UpgradeCode mismatch: {arch}")
        require(all(checks.get(name) == "passed" for name in ("MsiMetadata", "StagedPayload", "MsiFileTable", "MsiEmbeddedPayload")) and checks.get("OnlineUpdateIntegration") == "absent", f"MSI integrity checks failed: {arch}")
        payload_by_path = inventory(payload, f"{arch} payload")
        original_by_path = inventory(originals, f"{arch} official MSIX")
        require(len(original_by_path) == p.get("OfficialPayloadFiles") and all(payload_by_path.get(key) == item for key, item in original_by_path.items()), f"Official MSIX file mismatch: {arch}")
        require(inventory(msi_files, f"{arch} embedded MSI") == payload_by_path, f"MSI extracted contents mismatch: {arch}")
        binary_paths = {i["Path"] for i in originals if Path(i["Path"]).suffix.lower() in {".exe", ".dll"}}
        require(binary_paths and len(signatures) == len(binary_paths) == p.get("SignedBinaryFiles") and {i.get("Path") for i in signatures} == binary_paths, f"Incomplete binary signature scan: {arch}")
        require(all(i.get("Status") == "Valid" and re.search(r"(?:^|,\s*)O=Microsoft Corporation(?:,|$)", i.get("SignerSubject", "")) for i in signatures), f"Microsoft signature validation failed: {arch}")
        require(len({i.get("Pattern") for i in bom}) == len(bom) and all(i.get("Architecture") == [arch] and i.get("FileType") == "Product" for i in bom), f"Invalid BOM architecture: {arch}")
        sums = {}
        for line in (folder / "SHA256SUMS").read_text(encoding="utf-8-sig").splitlines():
            match = re.fullmatch(r"([0-9a-f]{64})  ([^/\\]+)", line)
            require(match and match[2] not in sums, f"Invalid per-architecture checksum list: {arch}")
            sums[match[2]] = match[1]
        actual_files = {f.name for f in folder.iterdir() if f.is_file() and f.suffix in {".msi", ".json"}}
        require(set(sums) == actual_files == records | {expected_name}, f"Architecture checksum coverage mismatch: {arch}")
        require(all(digest(folder / name) == expected_hash for name, expected_hash in sums.items()), f"Architecture artifact hash mismatch: {arch}")
        packages[arch] = {"Architecture": arch, "MsiFile": expected_name, "MsiSHA256": msi_hash, "MsiProductVersion": checks["MsiProductVersion"], "MsiUpgradeCode": checks["MsiUpgradeCode"], "PayloadFiles": len(payload), "OfficialPayloadFiles": len(originals), "SignedBinaryFiles": len(signatures), "MsiFileCount": len(msi_files), "WixVersion": p["WixVersion"], "WixArchiveSHA256": p["WixArchiveSHA256"]}
        for name in aggregate:
            aggregate[name].extend({**item, "PackageArchitecture": arch} for item in load(folder, name))
        for name in sums:
            destination_name = expected_name if name == expected_name else f"{arch}-{name}"
            require(destination_name not in copies, f"Duplicate release asset: {destination_name}")
            copies[destination_name] = folder / name
    require(set(packages) == set(expected_architectures), f"Built architecture set does not match selected architectures: expected {sorted(expected_architectures)}, found {sorted(packages)}; searched {directory}")
    require(common_selection is not None, "No official MSIX packages were downloaded")
    # Publish the exact standalone script used by the matrix jobs as a downloadable release asset.
    builder = Path(__file__).with_name("Build-Msi.ps1")
    builder_hash = digest(builder)
    for source in copies.values():
        if source.name == "provenance.json":
            require(load(source.parent, source.name).get("BuilderScriptSHA256") == builder_hash, "Package builder script differs from publication commit")
    copies["Build-Msi.ps1"] = builder
    bundle = common_selection["Bundle"]
    combined = {
        "Version": version, "Tag": tag, "PackagingMode": "OfficialMSIX", "Architectures": expected_architectures,
        "AutomationCommit": environment["AUTOMATION_COMMIT"], "SourceCommit": environment["BUILT_COMMIT"],
        "SourceRepository": repository, "BuildUrl": f"https://github.com/{repository}/actions/runs/{environment.get('GITHUB_RUN_ID', '')}",
        "OfficialBundleURL": official_url, "OfficialBundleSHA256": bundle["SHA256"], "OfficialReleaseCommit": bundle["OfficialCommit"],
        "OriginalFilesPreserved": True, "OnlineUpdateIntegration": False, "MicrosoftSignedInstaller": False,
        "BuilderScriptSHA256": builder_hash, "Packages": [packages[a] for a in expected_architectures],
    }
    output_json = {
        "provenance.json": combined,
        "package-checks.json": {"Architectures": [packages[a] for a in expected_architectures], "MsiMetadata": "passed", "StagedPayload": "passed", "MsiFileTable": "passed", "MsiEmbeddedPayload": "passed"},
        "official-msix.json": common_selection,
        **aggregate,
    }
    # Preserve a flat package's original records before replacing root records with summaries.
    # Later runs validate these originals through the same per-artifact directory scan.
    if flat_package is not None:
        arch = load(flat_package, "provenance.json")["Architecture"]
        saved_package = directory / f"msi-package-{tag}-{arch}"
        require(not saved_package.exists(), f"Package directory already exists: {saved_package}")
        saved_package.mkdir()
        for name in sorted(records | {packages[arch]["MsiFile"], "SHA256SUMS"}):
            shutil.copyfile(flat_package / name, saved_package / name)
        copies = {name: saved_package / source.name if source.parent == flat_package else source for name, source in copies.items()}
    # Validate all matrix jobs before materializing assets. Reruns rebuild the same release layout.
    for name, source in copies.items():
        shutil.copyfile(source, directory / name)
    for name, value in output_json.items():
        (directory / name).write_text(json.dumps(value, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    title = f"PowerShell {version} · Windows {', '.join(expected_architectures)} MSI (official MSIX payload)"
    notes = [f"# PowerShell {version} · Windows MSI", "", "- 构建方式：官方 MSIX 内部载荷打包", f"- 官方载荷：[PowerShell {version} MSIX bundle]({official_url})", f"- 官方发行提交：`{bundle['OfficialCommit']}`", f"- Bundle SHA-256：`{bundle['SHA256']}`", "", "| 架构 | MSI | SHA-256 | 载荷文件 | 签名二进制 |", "| --- | --- | --- | ---: | ---: |"]
    for arch in expected_architectures:
        package = packages[arch]
        notes.append(f"| {arch} | `{package['MsiFile']}` | `{package['MsiSHA256']}` | {package['PayloadFiles']} | {package['SignedBinaryFiles']} |")
    notes += ["", f"- 打包提交：`{environment['AUTOMATION_COMMIT']}`", f"- 构建记录：[GitHub Actions]({combined['BuildUrl']})", "", "全部官方 EXE/DLL 的 Microsoft 签名以及每个 MSI 的文件表和内嵌文件 SHA-256 均已核验。", "下载 `Build-Msi.ps1` 即可在 Windows 本地打包，默认选择最新稳定版 x64。", "构建信息见 `provenance.json`、`package-checks.json` 和带架构前缀的原始记录。", "此 MSI 由社区打包，安装包本身未由 Microsoft 签名。", ""]
    assets = sorted(set(copies) | set(output_json))
    (directory / "SHA256SUMS").write_text("".join(f"{digest(directory / name)}  {name}\n" for name in assets), encoding="utf-8")
    return title, "\n".join(notes), assets + ["SHA256SUMS"]


def prepare(directory: Path, environment):
    if environment.get("PACKAGING_MODE") == "OfficialMSIX":
        return prepare_official_msix(directory, environment)

    def load(name):
        return json.loads((directory / name).read_text(encoding="utf-8-sig"))

    def require(condition, message):
        if not condition:
            raise ValueError(message)

    tag = environment["VERSION_TAG"]
    mode = environment["PACKAGING_MODE"]
    require(re.fullmatch(r"v\d+\.\d+\.\d+(?:-(?:preview|rc)\.\d+)?", tag), "Unsupported version tag")
    version = tag[1:]
    expected_name = f"PowerShell-{version}-win-x64.msi"
    p = load("provenance.json")
    checks = load("package-checks.json")
    payload = load("payload-sha256.json")
    msi_files = load("msi-files-sha256.json")
    bom = load("windows-bom.json")
    require(p["Tag"] == tag and p["Version"] == version, "Package version mismatch")
    require(p["PackagingMode"] == mode, "Package mode mismatch")
    require(p["SourceCommit"] == environment["BUILT_COMMIT"], "Source commit mismatch")
    require(p["AutomationCommit"] == environment["AUTOMATION_COMMIT"], "Automation commit mismatch")
    require(p["SourceRepository"] == environment["GH_REPO"], "Source repository mismatch")
    require(p["OnlineUpdateIntegration"] is False, "Unexpected online update integration")
    require(p["MicrosoftSignedInstaller"] is False, "Unexpected installer signing claim")
    require(p["MsiFile"] == checks["MsiFile"] == expected_name, "MSI filename mismatch")
    with (directory / expected_name).open("rb") as stream:
        actual_hash = hashlib.file_digest(stream, "sha256").hexdigest()
    require(actual_hash == p["MsiSHA256"] == checks["MsiSHA256"], "MSI hash mismatch")
    require(checks["MsiTemplate"].split(";")[0] == "x64", "MSI is not x64")
    require(checks["MsiProductVersion"] == p["MsiProductVersion"], "MSI version mismatch")
    require(re.fullmatch(r"\{[0-9A-Fa-f-]{36}\}", checks["MsiProductCode"]), "Invalid MSI product code")
    upgrade_code = "{39243D76-ADAF-42B1-94FB-16ECF83237C8}" if "-" in version else "{31AB5147-9A97-4452-8443-D9709F0516E1}"
    require(checks["MsiUpgradeCode"].upper() == upgrade_code, "MSI UpgradeCode mismatch")
    require(checks["MsiMetadata"] == checks["StagedPayload"] == checks["MsiFileTable"] == checks["MsiEmbeddedPayload"] == "passed", "Package checks failed")
    require(isinstance(payload, list) and len(payload) > 0, "Empty payload inventory")
    require(len(payload) == p["PayloadFiles"] == checks["PayloadFiles"] == checks["MsiFileCount"] == len(msi_files) == len(bom), "Payload inventory count mismatch")
    require(sorted(msi_files, key=lambda item: item["Path"]) == sorted(payload, key=lambda item: item["Path"]), "MSI extracted contents mismatch")
    by_path = {}
    for item in payload:
        path = item["Path"]
        require(isinstance(path, str) and path and "\\" not in path and not path.startswith("/") and ":" not in path and ".." not in path.split("/"), "Invalid payload path")
        require(path not in by_path and re.fullmatch(r"[0-9a-f]{64}", item["SHA256"]), "Invalid or duplicate payload entry")
        by_path[path] = item["SHA256"]
    require(len({item["Pattern"] for item in bom}) == len(bom), "Duplicate BOM patterns")
    require(all(item["Architecture"] == ["x64"] and item["FileType"] in ("Product", "NonProduct") for item in bom), "Invalid BOM entry")

    assets = [expected_name, "SHA256SUMS", "provenance.json", "package-checks.json", "payload-sha256.json", "msi-files-sha256.json", "windows-bom.json"]
    lines = [f"# PowerShell {version} · Windows x64 MSI", ""]
    if mode == "OfficialZIP":
        m = load("official-zip.json")
        originals = load("official-files-sha256.json")
        signatures = load("official-signatures.json")
        require(m["VersionTag"] == tag and m["Version"] == version, "Official ZIP version mismatch")
        require(m["AutomationCommit"] == p["AutomationCommit"] == p["SourceCommit"], "Official ZIP automation mismatch")
        require(m["PrivateTagCommitAtStart"] == environment["TAG_COMMIT_AT_START"], "Official ZIP tag snapshot mismatch")
        require(p["OriginalFilesPreserved"] is True, "Original ZIP files were not preserved")
        require(p["OfficialZipSHA256"] == m["ZIP"]["SHA256"] and p["OfficialReleaseCommit"] == m["ZIP"]["OfficialCommit"], "Official ZIP origin mismatch")
        official_url = f"https://github.com/PowerShell/PowerShell/releases/download/{tag}/PowerShell-{version}-win-x64.zip"
        require(p["OfficialZipURL"] == m["ZIP"]["URL"] == official_url, "Official ZIP URL mismatch")
        require(isinstance(originals, list) and len(originals) == p["OfficialPayloadFiles"] > 0, "Original ZIP inventory count mismatch")
        require(len({item["Path"] for item in originals}) == len(originals), "Duplicate original ZIP files")
        require(all(by_path.get(item["Path"]) == item["SHA256"] for item in originals), "Original ZIP file hash mismatch")
        signed_pwsh = [item for item in signatures if item["Path"] == "pwsh.exe"]
        require(len(signed_pwsh) == 1 and signed_pwsh[0]["Status"] == "Valid" and "Microsoft" in signed_pwsh[0]["SignerSubject"], "Official PowerShell signature mismatch")
        assets += ["official-zip.json", "official-files-sha256.json", "official-signatures.json"]
        title = f"PowerShell {version} x64 MSI (official ZIP payload)"
        lines += ["- 构建方式：官方 ZIP 载荷打包", f"- 载荷来源：[PowerShell {version} Windows x64 ZIP]({official_url})", f"- 官方发行提交：`{p['OfficialReleaseCommit']}`", f"- ZIP SHA-256：`{p['OfficialZipSHA256']}`", "", "官方 ZIP 中的 PowerShell 文件及其现有签名保持不变。"]
    elif mode == "SourceBuild":
        m = load("source-build.json")
        require(m["VersionTag"] == tag and m["Version"] == version, "Source selection version mismatch")
        require(m["SourceCommit"] == p["SourceCommit"] == m["PrivateTagCommitAtStart"] == environment["TAG_COMMIT_AT_START"], "Source selection commit mismatch")
        require(m["AutomationCommit"] == p["AutomationCommit"] and m["SourceRepository"] == p["SourceRepository"], "Source selection automation mismatch")
        assets += ["source-build.json"]
        title = f"PowerShell {version} x64 MSI (source build)"
        source_url = f"https://github.com/{p['SourceRepository']}/tree/{p['SourceCommit']}"
        lines += ["- 构建方式：源码编译后打包", f"- 源码标签：`{tag}`", f"- 源码提交：[{p['SourceCommit']}]({source_url})", f"- .NET SDK：`{p['DotNetSdk']}`", f"- 目标框架：`{p['TargetFramework']}`"]
    else:
        raise ValueError("Unsupported packaging mode")

    sums = {}
    for line in (directory / "SHA256SUMS").read_text(encoding="utf-8-sig").splitlines():
        match = re.fullmatch(r"([0-9a-f]{64})  ([^/\\]+)", line)
        require(match and match[2] not in sums, "Invalid checksum manifest entry")
        sums[match[2]] = match[1]
    require(set(sums) == set(assets) - {"SHA256SUMS"}, "Checksum manifest does not cover exactly this build's assets")
    for name, expected in sums.items():
        with (directory / name).open("rb") as stream:
            require(hashlib.file_digest(stream, "sha256").hexdigest() == expected, f"Artifact hash mismatch: {name}")

    lines += ["", f"- MSI 文件：`{expected_name}`", f"- MSI SHA-256：`{actual_hash}`", f"- WiX：`{p['WixVersion']}`", f"- 打包提交：`{p['AutomationCommit']}`", f"- 构建记录：[GitHub Actions]({p['BuildUrl']})", "", "本 MSI 由本仓库自行生成。文件校验与构建信息见 `SHA256SUMS`、`provenance.json` 及随包记录。", ""]
    return title, "\n".join(lines), assets


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--directory", type=Path, default=Path.cwd(), help="package artifact directory")
    args = parser.parse_args()
    directory = args.directory.resolve()
    title, notes, assets = prepare(directory, os.environ)
    (directory / "release-title.txt").write_text(title + "\n", encoding="utf-8")
    (directory / "release-notes.md").write_text(notes, encoding="utf-8")
    (directory / "release-assets.txt").write_text("\n".join(assets) + "\n", encoding="utf-8")
