# 自动压缩→自动续任务本地修复记录（2026-12-22）

## 范围

本轮只改本地候选，不提交、不推送、不触发 CI、不构建、不安装、不操作设备。目标是：轮数上限触发后自动压缩，摘要失败不把任务交给用户手动处理；摘要成功提交后自动接回原任务，已经完成的工具不得重跑。

## 已改

1. **修复 `invalid_history` 误挡自动续接**
   - 恢复票据新增 `historyStart`。
   - 指纹只覆盖“安全分界点之后、当前未完成任务的活动尾部”，不再把允许被压缩的旧历史全部纳入指纹。
   - 旧历史中存在没有 `dbMessageId` 的兼容行时，不再让自动路径直接失败；工具配对、任务指纹、供应商范围、marker 读回、token 下降等安全门仍保留。
   - 轮数恢复遇到 `invalidHistory` 后，先登记一次有界的自动修复压缩；修复成功才自动续接，失败不会无限循环。
   - 增加分原因日志：`entry_unresolved`、`task_fingerprint`、`execution_scope`，不再把不同原因混成一句提示。

2. **服务商客户端准入拒绝不再被当成“输入太大”**
   - `ProviderClientAdmissionRejection` 不进入分段拆分重试，避免同一个被拒请求最多重复 8 次。
   - 普通摘要会自动跳过被拒候选，按已有候选环尝试下一个。
   - 轮数恢复仍保持原任务使用的主服务商；只有该服务商明确返回客户端准入拒绝时，才允许使用另一个候选**只生成摘要**，不改会话绑定、不改后续任务服务商。

## 本地回归

通过：

- `test_compact_resume_20261212.py --source-only`
- `test_auto_compact_continue_20261213.py --source-only`
- `test_compact_summary_task_safety_20261212.py`：源契约与破坏性变异均拒绝
- `test_compact_lifecycle_trace_20261128.py`
- `test_compact_network_trace_20261128.py`
- `test_compaction_progress_20261219.py --source-only`
- `test_autocompact_entry_160649.py`
- `test_compact_summary_recovery_20261128.py`
- `test_turn_summary432.py`：11 contracts、19 mutants、error preservation source pass
- 新增 `test_compaction_admission_fallback_20261222.py`
- 修改/新增 Python 回归脚本 `py_compile` 通过
- `git diff --check` 通过

## 未验证

- 当前 iSH 没有 Swift/Xcode：未做 Swift 5/6 原生编译、actor 隔离检查、真实 macOS Theos/Apple 构建。
- 未在真机重现轮数上限、服务商 403、取消、断网、多队列附件场景；未证明真机已经自动续接。
- 未推送、未云编、未生成包、未安装，未注销/重启。

## 关键文件 SHA256

- `src/ios/Agent/Chat/AIChatViewModel.swift`: `0a3fdb37d78345da887c29a95b050959ec30259706f1ab4cec077265311c04b3`
- `src/ios/Agent/Chat/AIChatViewModel+Compaction.swift`: `dfd833d4bb299d62a7f4adaf470b5d22defb97612f0e82865f87ebaceecc919b`
- `scripts/test_compaction_admission_fallback_20261222.py`: `0f41a9ad0e78d49d2348e574bef7cb9e409d7544524c0262bfb57c8dc7982958`



## 追加修复：并发会话把恢复误判为未恢复（23:xx）

### 现场证据

设备日志中同一自动恢复尝试 `D71212CD-AC94-4A0F-AAF0-8DE9A4CCF75D`（session hash `dcbc46384295375d`）显示：摘要请求 HTTP 200、完整结束、marker `persisted=1/readback=1`、历史 `102→67`，随后自动重发 `retry_begin`，但最终 `end outcome=not_restored`。同一时间设备还有多个会话使用相同 provider scope。

源码核对发现：`ProviderTurnHistory` 原来按 provider scope 只保存一条最新 observation；另一个会话的轮数拒绝会覆盖该行，旧任务回来验证时因为 `rows[scope].observationId != observation.observationId` 被判定为失败。于是摘要和重发都成功，最后仍被错误标成 `not_restored`。

### 本地修复

- 新增进程内 `pendingObservations[observationId]`，每个自动恢复任务按自己的 observation ID 验证。
- 新拒绝只更新未来学习用的最新 durable row，不再撤销已经在进行中的另一个会话恢复。
- 当前 observation 验证成功但 durable row 已更新时，保留新 row，同时当前任务仍按成功恢复处理。
- 验证票据消费一次，仍保留 scope、数量减少、任务有效性和取消检查。

源契约回归已通过；Swift/Xcode、云编、真机仍未跑。新增文件哈希：`ProviderTurnCompaction.swift` SHA256 `812f08a36afd88a5f4575abca03778e6ea194f134dd4de311e431d9d2122de54`。

当前状态：`LOCAL_REPAIR_SOURCE_PASS_NATIVE_AND_DEVICE_NOTRUN_STOP_BEFORE_PUSH`。
