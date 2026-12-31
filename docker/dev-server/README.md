# 隔离开发服

从仓库根用 `workbenches/workbench server dev up|status|stop|cli` 管理开发服。账号、数据和部署只属于本机开发环境。

## 准备

- [Compose](compose.yaml) 使用 `ghcr.io/beidoums/beidou-server-all:v1.12` 与 MySQL 8.4.0。游戏镜像自带 `BeiDou.jar`、JRE 21、WZ 和脚本；管理 CLI 单独挂载。
- 使用[官方 beidou-cli v1.0.5](https://github.com/BeiDouMS/beidou-cli/tree/eaffe8849a5d0f57f986ba95c92b108e3d7b625d) JAR。本机把 JAR 绝对路径写入 `private/workbenches/config/dev-server.env` 的 `BEIDOU_DEV_CLI_JAR`。
- `dev-server.env` 权限保持 `0600`，只放本机开发参数；不提交、不复制到公开记录。

## 网络与数据

- 两个服务使用 Compose 默认网络和 Docker DNS：客户端通过服务名 `beidou-server-all` 访问游戏，数据库通过 `beidou-db` 访问。
- 不发布宿主端口。游戏镜像不包含管理 CLI；CLI 从本机只读挂载。
- MySQL 数据在容器数据卷中，不使用命名卷。`server dev stop` / `up` 保留现有容器和数据；`docker compose down`、删除数据库容器或重建开发库会清空开发数据。开发数据可丢弃；重建后按开发任务重新准备账号和角色，不必另行询问。
- [application.yml](application.yml) 是开发服固定模板：数据库 root、JWT、seed admin 密码和对外服务名 `beidou-server-all` 写死，仅用于本机隔离环境。[start.sh](start.sh) 把 `BEIDOU_DEV_ADMIN_PASSWORD` 应用到 seed admin。

## 管理调用

用 `workbenches/workbench server dev cli --help` 查看[入口](cli.sh)。它把参数交给官方 JAR，不执行操作者提供的 shell 或 SQL；容器身份和 `user.home` 固定，连接指向容器内 `127.0.0.1:8686`。

```bash
workbenches/workbench server dev cli version
workbenches/workbench server dev cli call GET /server/v1/version
workbenches/workbench server dev cli call GET /server/v1/online
workbenches/workbench server dev cli call GET /server/v1/world/list
```

从当前工作树根目录运行，使用 Python 3.10+ 与 PyYAML 6。将 `DEV_ROLE_DIR` 设为**主检出**中 `private/workbenches/dev/NAME` 的绝对目录路径，确认角色 `config.yml` 权限为 `0600`。快照含密码，只能直接通过管道传给注册命令，不单独执行、显示或记录，也不把密码写进命令参数。

```bash
set +x
set -o pipefail
python3 -B cli/beidou_pilot/workbench_config.py snapshot "${DEV_ROLE_DIR:?请指定主检出的开发角色目录}" |
  jq -c '{name:.username, password, language:3}' |
  workbenches/workbench server dev cli register
```

`register` 调用官方 `call --force POST /account/v1`。`register`/`give` 只返回业务码，`20000` 为成功；结果不明时先核对现状，不重复注册或发放物品。接口不创建玩家角色，也不返回 CID。

角色入图并核对世界和正 CID 后，`give WORLD CID` 支持物品、换图、经验、金币：

```bash
workbenches/workbench server dev cli give "$WORLD" "$CID" item "$ITEM_ID" "$COUNT"
workbenches/workbench server dev cli give "$WORLD" "$CID" map "$MAP_ID"
workbenches/workbench server dev cli give "$WORLD" "$CID" exp "$POINTS"
workbenches/workbench server dev cli give "$WORLD" "$CID" mesos "$AMOUNT"
```

发经验不是直接设置等级；实际道具、地图或等级由客户端核对。入口不提供容器 shell 或 SQL。离线合同测试用假 Java 进程验证透传参数：

```bash
python3 docker/dev-server/test_cli.py
python3 docker/dev-server/test_character_fixture.py
```

## 精确准备测试角色

若测的是转职**之后**的战斗、位移或技能行为，不需要从一级练上去。先按[客户端操作指南](../../.agents/skills/beidou-pilot-client/references/first-login.md#缺少账号或角色)新建独享测试角色，或选一个空闲专用角色；在原版核对名称和当前职业后，关闭该角色客户端。不要停整个开发服，也不要改其他人的角色。

[character-fixture](character-fixture) 从主检出 `dev/ROLE` 的 `config.yml` 读取账号和 CID，使用世界 0。将下面的 `dev/ROLE`、`EXACTNAME` 和 `--expect-job` 替换为实际工作台、游戏角色名和原职业。其余参数示例把新手准备为会双飞斩和快速暗器的 30 级刺客：

```bash
workbenches/workbench dev/ROLE close

docker/dev-server/character-fixture dev/ROLE --character EXACTNAME --expect-job 0 \
  --level 30 --dex 25 --job 410 \
  --skill 4001344:10 --skill 4100000:5 --skill 4101003:1
```

- **预览是默认方式。** 用只读事务核对离线账号、CID、世界、精确角色名和当前职业，并显示改写前的值。请先确认角色和改动，再把原命令附加 `--apply`；写入后同时输出结果。职业条件不匹配时不写。若错误发生在写入之后且结果不明，先重新观察，不重复运行。
- 工具只连接本机 Docker socket 上唯一匹配固定 dev Compose 标签、无端口映射且未使用宿主网络的数据库。不会接受其他环境、服务器地址、账号凭据或任意 SQL。写入会和标准工作台的新启动互斥，并在数据库事务内再次核对账号确实已离线；不要在其他客户端同时登录该账号。
- 可设置级别、职业、STR/DEX/INT/LUK、AP，以及显式技能等级。**改变级别会把经验清零**，不会补发 AP/SP、重算 HP/MP、加默认技能或改任务。技能条目按角色和技能 ID 写入；`--skill ID:LEVEL:MASTER` 可以显式指定技能上限。装备、消耗品和位置优先用开发服 CLI，再在客户端核对。
- 重新登录目标角色，用 `snapshot` 核对级别、职业、属性和技能；在其 `STATE.md` 留下测试条件和来源。本流程只准备测试夹具，不能作为自然升级、转职、技能前置或任务流程已通过的证据；禁止用于常驻服。
