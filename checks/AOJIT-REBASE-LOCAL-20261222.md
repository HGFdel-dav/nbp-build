# AOJIT 当前 APK 基线重定（本地，2026-12-22）

## 结果

官方 build16 app catalog 的 **25 个**模块目标已全部核对出当前 Alpine v3.21 aarch64 包、模块路径、APK SHA256、模块 SHA256 和 ELF build-id。新清单：`checks/AOJIT-CURRENT-BASELINE-LOCAL-20261222.json`。

- 保持 436 bundled Alpine 3.21.0 rootfs 的 5 个核心模块不变：musl、BusyBox、zlib、libcrypto、libssl。
- 其余 20 个官方 catalog 项：6 项的当前模块 build-id 与旧 catalog 完全一致；14 项需要新 build-id（Python 主库与 10 个扩展算 11 项，另 Node、PCRE2、SSH、OpenSSH 的 ssh 模块共 14 项）。没有把旧/新镜像混用。
- 已在独立本地候选同步更新 25 项 build-id/package lock、录制脚本 APK 版本和静态测试预期。
- 此次只改静态输入基线和检查条件；**没有生成 `.S`/`.o`/`.a`，没有跑录制器、Apple 构建、云编或设备验证**。

## 当前包关键差异

与旧 catalog 相比，当前 APK module build-id 改变的目标：`python`, `pyjson`, `pyhashlib`, `pyblake2`, `pystruct`, `pydatetime`, `pybinascii`, `pymath`, `pyzlib`, `pysocket`, `pyselect`, `node`, `pcre2`, `ssh`。

版本包输入：Python 3.12.16-r0、Node 22.23.5-r0、PCRE2 10.43-r1、OpenSSH client 9.9_p2-r1。当前下载 APK 与 module digest 在 JSON 清单逐项记录；五个 core 仍来自 436 bundled rootfs，不能被 apk install 覆盖。

## 回归

- JIT 清单、基线/模块路径交叉核对：`test_aojit_ci.py` **20/20**。
- 界面/工作流约束：`test_aojit_ios15_app_candidate.py` **22/22**。
- 制品消费mock与负例：`test_verify_aojit_artifact.py` **6/6**。
- 437 App 输入清单由独立检查确认：**4595/4595** 条索引与待提交树逐项一致。

以上为静态/离线验证，不是 macOS 录制或 iPhone AOT 命中证明。

状态：`NEW_CURRENT_APK_BASELINE_STATIC_PASS_RECORDING_AND_APP_BUILD_NOTRUN`
