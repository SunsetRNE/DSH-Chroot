"""模块变体表（2026-12-21 用户定）。

同一个模块 id 的两个互斥产物，只差「默认审批方式」与更新渠道：

    approval   —— 默认审批：runtime.permission_mode=workspace-write（DSH 的出厂默认），
                  渠道 update.json，产物 build/*，包名 DSH-Chroot-<version>.zip
    fullaccess —— 默认不审批：runtime.permission_mode=danger-full-access，
                  渠道 update-fullaccess.json，产物 build/fullaccess/*，
                  包名 DSH-Chroot-<version>-fullaccess.zip

壳把 runtime.permission_mode 原样作为 DSH_PERMISSION_MODE 传给容器里的 dsh
（service.sh 的 rt_runtime_opts / rt_perm_env）。DSH 用这一个变量同时决定沙箱模式与审批策略。

gen-version.py 与 build-module.py 共用本表；别处不许再抄一份。
"""

VARIANTS = (
    {"key": "approval", "suffix": "", "permission_mode": "workspace-write"},
    {"key": "fullaccess", "suffix": "-fullaccess", "permission_mode": "danger-full-access"},
)
