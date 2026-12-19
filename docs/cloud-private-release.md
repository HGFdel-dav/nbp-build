# OpenMinis 云端出包 → 私有应用更新通道（历史方案）

> 自 build 435 单仓迁移候选起，该双仓控制方案已停用；对应 workflow 归档为 `.github/archived-workflows/openminis-cloud-release.yml.disabled`，不再由 Actions 发现。当前流程见 [单公开仓更新通道](single-repo-release.md)。以下仅保留旧实现与审计背景，不能作为当前操作步骤。

## 用户看到的结果

以后发起一次“生成新版”任务，唯一对外完成状态是：**云端构建成功、原包验包通过、原私有更新通道发布并回读成功**。不把只完成公开构建当作整个交付成功。用户不必再要求“把包发布过去”，无需在手机上下载后再上传。

正常入口是私有 `Niubiprass/OpenMinis` 正式分支的 `openminis-cloud-release.yml`。它调用一次公开 `HGFdel-dav/nbp-build` 的现有构建工作流；公开构建成功后，私有云任务接收现有密封交付，验相同的原始 IPA，使用原持久事务发布 `beta-latest`，完整下载线上IPA重算SHA256，最后才写 `COMPLETE.json`。不会启动第二次编译。

## 安全分工与凭据

- **公开构建任务**：仍 `contents:read`、原SDK/原生/签名门、现有密封产物交付；不持有私有仓发布令牌或收件私钥。新增 `release_request` 只用于精确关联run，不授予发布权限。
- **私有云任务**：固定原私有仓ID/正式分支/工作流；写权限只在该私有job，使用它自己的 `github.token` → `GH_TOKEN`，不用用户PAT冒充内置令牌。
- 私有仓需另行配置 `CLOUD_BUILD_TOKEN`：仅可访问公开构建仓，Actions读写用于指定workflow dispatch/查询，Deployments写用于现有protected environment的正常审批；若环境禁止此身份审批，流程停止，不绕过环境规则。实际令牌权限/环境资格须部署时按官方API验证。
- `ORIGIN_IPA_RECIPIENT_KEY`：原有合法收件密钥的GitHub Actions secret，仅存在于私有release步骤；控制器将其写到私有runner临时0600文件，调用既有OpenSSL CMS接收接口，使用后清理。不入源码、日志或artifacts。**本地准备阶段没有读取真实私钥内容、写入GitHub secret或变更凭据。**
- 配置上述两个私有仓secret、推送工作流及首次云端验收均需单独确认。本地文件存在不代表这些云端条件已具备。

## 原包绑定与失败处理

- 源码HEAD/tree/直接父提交与每版完整输入声明一致；公开main与私有正式分支必须同源。
- 构建run/attempt、workflow/repo、必要source/native/package/seal/upload步骤、两个artifact的归属/大小/SHA/时窗逐项核对。取消、失败、错误attempt、过期/替换产物均停止。
- 公开delivery ZIP只能含现有CMS文件，不接受明文IPA；不执行artifact中的代码。受信任源码里的原验包器独立检查实际IPA及权限。
- 构建一次只dispatch一次，回包丢失不盲重发。发布失败不重新编译：`source_run_id`/`source_attempt`选择同源成功run，走既有原包恢复发布；同号异包或旧run晚到拒绝。
- 旧IPA、旧索引和原标签保留。切换是两次rename，不是服务器原子交换；SIGKILL/断网时可能暂缺latest，依靠云端持久事务下一次同源恢复。新Host只允许事务绑定的old/ready精确ID恢复，兼容旧对象名字过时，不允许把别的备份提升为latest。
- 已上线版本仅重新验证，重验失败不倒退；失败/取消不产生“可以更新”的完成回执。

## 版本与测试边界

当前手机和线上434不动。本地流程候选预留build435及精确输入清单，营销版本仍1.16；没有因此生成435安装包或修改App业务功能。旧434输入声明保持原样。

本地测试均无网络、用假GitHub/合成IPA，标准CMS调用以stub代替；未使用真实私钥。覆盖一次dispatch、权限隔离、来源不匹配、取消、旧资产保留、缺latest恢复、同源续发和线上全量SHA检查。没有云端权限、真实CMS下载、GitHub取消时序或手机功能通过结论。

部署后仍须一次真实端到端验证，才能称“后续一键出包到更新通道已上线”。安装、App启停、注销、重启仍不包含在发布任务里。
