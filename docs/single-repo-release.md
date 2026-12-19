# OpenMinis 单公开仓编译与应用更新（build 435 迁移候选）

## 当前状态与用户结果

本文件描述本地候选实现，**不表示已推送、云编、发布或通过真机验收**。

目标只有 `HGFdel-dav/nbp-build`（GitHub repository ID `1485508175`），正式分支 `main`。经授权推送后，运行该仓 `openminis-app.yml` 的一次 `workflow_dispatch`：同次运行完成源码门、原生测试、编译、签名验包，再将相同原包发布到本仓 `beta-latest`，完整下载核对长度与 SHA256 后才报告完成。不再通过原私有仓控制，不在手机取包后上传，不自动另编一次。

该仓及其 Release 为公开：IPA、版本说明与更新清单可被匿名下载。用户已选择这个目标；不把私有凭据、收件私钥或环境值写入包、仓库或公共日志。发布使用该仓短期工作流令牌，构建仅内容/任务读取，发布任务单独持有 Release 写权限。

## 首次切换

已安装旧 434 的 App 更新地址写死在原私有仓，不能远程修改。首个迁移版需要用户从新仓下载并自行确认安装一次；新版本内的检查更新随后指向新公开仓。下载安装仍需用户单独确认，发布不等于安装。

## 发布约束

- 固定仓库 ID、公开属性、分支、workflow/event、HEAD、run/attempt、artifact 来源；候选与线上完整下载都核对原包长度和 SHA256。
- 首发允许没有旧 `latest.json`，但不伪造旧版本；已有通道保留旧包，拒绝降级和同号不同内容。
- 使用原持久事务完成切换；中断后仅对同一来源与记录续接。错来源、错 attempt、资产变化、失败或取消均停止，不盲重跑。
- 单仓发布器 `scripts/single_repo_release.py` 的 `prepare` 只读；`publish`/`resume` 的写操作只在来源与候选验证后开放。旧通用发布器的私仓常量和历史专用入口不改成任意目标。
- 旧双仓 workflow 已移出 `.github/workflows/`，归档后不会触发；原私有仓的既有 secrets 未由本次本地操作删除，也不被新流程读取。

## App 更新器

固定匿名读取上述公开仓、release 和 asset API；精确核仓 ID/owner/name/tag，不读 Keychain 或环境凭据，不调用 `/user`，不发送 Authorization/Cookie。保留清单解析上限、受限 CDN 与重定向、实际长度/SHA、取消和恢复归属、手动检查及退避。旧私有下载记录不能直接当成新通道记录恢复。

代码中部分 `PrivateUpdate*` 名字及提取标记为历史兼容保留，不表示仍要求私有授权。

本次的“同号异包拒绝”是发布端约束；旧客户端跨重新检查只拒绝版本倒退，没有把同一 build 永久绑定为同一 IPA 身份。该既有缺口未在本次静默扩改，不能说成客户端已具备此保护。新的原生夹具覆盖提取的模型/HTTP/URL/文件校验，不是完整后台更新状态机；实际缓存落盘恢复、在途取消、真实重定向回调及安装确认仍须另验。

## 验证分层

当前源码行为由 `test_single_repo_release.py`、`test_single_repo_workflow.py`、`test_single_repo_updater.py` 检查；公开更新器原生夹具用 `--require-native`，缺 Apple 工具必须非零退出，不能用源码契约冒充原生通过。

`single_repo_legacy_projection.py` 仅把已审核的当前差异精确逆投影为旧输入，用于保留历史断言；它不证明当前公开更新器或当前流水线实际运行。真实 GitHub API 权限、macOS Swift 5/6、完整 App 编签、线上发布回读和真机效果分别验收，未运行不得记为通过。
