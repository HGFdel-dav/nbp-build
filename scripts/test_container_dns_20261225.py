#!/usr/bin/env python3
"""Container DNS policy and wiring tests. Swift execution is mandatory in CI."""
from pathlib import Path
import os
import shutil
import subprocess
import tempfile

R = Path(__file__).resolve().parents[1]
I = R / "src/ios"

def between(text: str, start: str, end: str) -> str:
    a = text.find(start)
    b = text.find(end, a + len(start)) if a >= 0 else -1
    if a < 0 or b < 0:
        raise SystemExit(f"missing marked source block: {start} .. {end}")
    return text[a:b]

monitor = (I / "Shared/NetworkMonitor.swift").read_text()
policy = between(monitor, "// BEGIN ContainerDnsSettings", "// END ContainerDnsSettings")
kernel = (I / "iSH/ISHKernel.m").read_text()
config = (I / "Shared/Config/ConfigRegistry+Builtins.swift").read_text()
rootfs = (I / "Views/Rootfs/RootfsManagementView.swift").read_text()
project = (I / "Minis.xcodeproj/project.pbxproj").read_text()

checks = {
    "policy is compiled into the shipping network monitor": "@objc(MinisContainerDns)" in policy and "NetworkMonitor.swift in Sources" in project,
    "default Auto and empty Custom retain the existing system resolver": "case auto, custom" in policy and "Mode(rawValue: defaults.string(forKey: modeKey) ?? \"\") ?? .auto" in policy and "guard mode(defaults) == .custom" in policy and "guard !servers.isEmpty else { return nil }" in policy,
    "custom accepts only numeric IPv4/IPv6 and rejects scoped addresses": "inet_pton(AF_INET" in policy and "inet_pton(AF_INET6" in policy and "!token.contains(\"%\")" in policy,
    "UI is reachable from Rootfs management and reads back applied nameservers": "ContainerNetworkSection()" in rootfs and "ISHKernel.shared.refreshDns()" in rootfs and "MinisChat/dns/resolv.conf" in rootfs,
    "minis-config exposes both persisted read/write settings": "registerContainerNetwork(into: r)" in config and "ContainerDnsSettings.modeKey" in config and "ContainerDnsSettings.serversKey" in config and "parsed.invalid.isEmpty" in config,
    "kernel bridge applies custom before unchanged system-DNS path": "#import \"Minis-Swift.h\" // MinisContainerDns" in kernel and "customResolvConfForKernel" in kernel and kernel.index("customResolvConfForKernel") < kernel.index("res_ninit(&res)"),
    "network path refresh still runs through the same kernel entry": "ISHKernel.shared.refreshDns()" in monitor,
}
for name, ok in checks.items():
    print(("PASS " if ok else "FAIL ") + name)

failed = sum(not x for x in checks.values())
if failed:
    print(f"static checks={len(checks)} failed={failed}")
    raise SystemExit(1)

xcrun = shutil.which("xcrun")
if not xcrun:
    if os.environ.get("V64R_REQUIRE_SWIFT") == "1":
        print("FAIL Apple Swift compiler required but xcrun is unavailable")
        raise SystemExit(1)
    print(f"static checks={len(checks)}; native policy test SKIP (xcrun unavailable)")
    raise SystemExit(0)

harness = r'''import Foundation

func check(_ name: String, _ condition: @autoclosure () -> Bool) {
    if condition() { print("PASS " + name) }
    else { fputs("FAIL " + name + "\n", stderr); exit(1) }
}

@main enum ContainerDnsPolicyTests {
    static func main() {
        let parsed = ContainerDnsSettings.parse("8.8.8.8\n 1.1.1.1, 2001:4860:4860:0:0:0:0:8888;8.8.8.8")
        check("IPv4/IPv6 canonicalized and first-occurrence order preserved",
              parsed.servers == ["8.8.8.8", "1.1.1.1", "2001:4860:4860::8888"])
        check("valid input has no rejected tokens", parsed.invalid.isEmpty)
        let bad = ContainerDnsSettings.parse("fe80::1%en0 dns.google [::1] 1.1.1.1:53 256.1.1.1")
        check("zone, hostname, bracket, port and out-of-range IPv4 rejected",
              bad.servers.isEmpty && bad.invalid.count == 5)
        check("empty Custom list safely falls back to Auto",
              ContainerDnsSettings.customResolvConf(UserDefaults(suiteName: "dns-empty-\(UUID())")!) == nil)
        let suiteName = "dns-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        check("default mode is Auto", ContainerDnsSettings.mode(defaults) == .auto)
        defaults.set("custom", forKey: ContainerDnsSettings.modeKey)
        check("Custom without servers does not create an empty resolv.conf",
              ContainerDnsSettings.customResolvConf(defaults) == nil)
        defaults.set("1.1.1.1\n2606:4700:4700:0::1111\nnot-a-dns", forKey: ContainerDnsSettings.serversKey)
        let conf = ContainerDnsSettings.customResolvConf(defaults) ?? ""
        check("custom file contains only the validated numeric servers",
              conf.contains("nameserver 1.1.1.1\n") && conf.contains("nameserver 2606:4700:4700::1111\n") && !conf.contains("not-a-dns") && !conf.contains("search "))
        check("Auto returns nil so the kernel uses the legacy system resolver",
              ContainerDnsSettings.customResolvConf(UserDefaults(suiteName: "dns-auto-\(UUID())")!) == nil)
    }
}
'''
with tempfile.TemporaryDirectory(prefix="minis-dns-") as temp:
    temp_path = Path(temp)
    source_file = temp_path / "ContainerDnsSettings.swift"
    main_file = temp_path / "main.swift"
    binary = temp_path / "dns-tests"
    source_file.write_text("import Foundation\nimport Darwin\n" + policy)
    main_file.write_text(harness)
    compile_result = subprocess.run([xcrun, "swiftc", "-parse-as-library", str(source_file), str(main_file), "-o", str(binary)], text=True, capture_output=True)
    if compile_result.returncode:
        print(compile_result.stdout, end="")
        print(compile_result.stderr, end="")
        raise SystemExit(1)
    run = subprocess.run([str(binary)], text=True, capture_output=True)
    print(run.stdout, end="")
    print(run.stderr, end="")
    if run.returncode:
        raise SystemExit(run.returncode)
    print(f"static checks={len(checks)}; native policy checks passed")
