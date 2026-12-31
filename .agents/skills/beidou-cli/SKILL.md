---
name: beidou-cli
description: 查询北斗隔离开发服的在线状态、版本和世界列表，注册开发账号，或给已入图的开发角色发物品、加经验、加金币、传送地图以准备测试场景。使用宿主工作台的服务端 CLI；角色登录、建角、运行 Lua 和游戏内验证由客户端技能负责。
---

# 北斗开发服 CLI

在仓库根目录运行 `workbenches/workbench server dev cli`。工作台会核验开发服身份，并在对应游戏容器内调用官方 `beidou-cli`。本技能沿用服务器工作区的 `beidou-cli` 操作约定，入口和可用命令以本项目的[开发服指南](../../../docker/dev-server/README.md#管理调用)为准。授权仅限 `dev` 分区；未启动或配置不符时，不切换到 `live`，也不借用宿主的管理凭据。

## API 文档从哪里查

`apis` 显示的是**官方管理 CLI JAR 自带的静态接口表**。下表说明的是常见布局，具体版本和条目以实际 `--help`、`apis` 与 `version` 为准（文中版本号仅作示例，不保证与当前运行一致）。在 `beidou-cli` v1.0.5 中，[ApiListCommand 的 `APIS` 表](https://github.com/BeiDouMS/beidou-cli/blob/eaffe8849a5d0f57f986ba95c92b108e3d7b625d/src/main/java/org/gms/command/ApiListCommand.java#L42-L53)逐项记录 HTTP 方法、路径、简述和敏感标记；[`apis` 命令](https://github.com/BeiDouMS/beidou-cli/blob/eaffe8849a5d0f57f986ba95c92b108e3d7b625d/src/main/java/org/gms/command/ApiListCommand.java#L172-L194)只筛选、打印这张表，不向游戏服务端请求文档。官方另有 [CLI 使用指南](https://github.com/BeiDouMS/beidou-cli/blob/eaffe8849a5d0f57f986ba95c92b108e3d7b625d/beidou-cli.md)，用于查命令语法。

- **查接口索引**：运行 `workbenches/workbench server dev cli apis` 查看全表，或用 `apis server`、`apis give` 等按主题筛选。清单表头的 `Server v1.10` 是写在 CLI 里的参考版本。
- **查实际服务**：HTTP 接口由游戏服务端 `BeiDou.jar` 实现。用 `call GET /server/v1/version` 查询运行版本；清单中的条目不能证明当前版本支持该接口或参数，当前值以实际响应为准。
- **查可用操作**：以 `workbenches/workbench server dev cli --help` 和官方 `apis` 为准，核对服务端响应。

## 查询开发服

```bash
workbenches/workbench server dev status
workbenches/workbench server dev cli --help
workbenches/workbench server dev cli call GET /server/v1/online
workbenches/workbench server dev cli call GET /server/v1/version
workbenches/workbench server dev cli call GET /server/v1/world/list
```

`cli version` 单独显示管理工具版本。查询要检查业务 `code=20000` **以及所需的 `data`**：确认在线还要看到 `data=true`。本入口把命令交给官方 CLI；`register`/`give` 只投影业务码。

## 准备开发角色

1. **已有角色优先确认身份。** 用 `.agents/skills/beidou-pilot-client/scripts/pilot workbench search --env dev` [只读筛选角色](../../../docs/CLI.md#只读查询工作台档案)。停机不代表空闲，先核对认领和在线情况，再用 `workbenches/workbench dev/NAME snapshot` 确认已入图、角色 ID 与目标相符。`give` 使用角色的世界编号（从 0 开始）和实际正 CID；账号 ID、频道号都不能代替它们。
2. **需要新账号时才注册。** 从当前工作树根目录运行，使用 Python 3.10+ 与 PyYAML 6。将 `DEV_ROLE_DIR` 设为**主检出**中 `private/workbenches/dev/NAME` 的绝对目录路径，确认角色 `config.yml` 权限为 `0600`。快照含密码，只能直接通过管道传给注册命令，不单独执行、显示或记录，也不把密码写进命令参数。

   ```bash
   set +x
   set -o pipefail
   python3 -B cli/beidou_pilot/workbench_config.py snapshot "${DEV_ROLE_DIR:?请指定主检出的开发角色目录}" |
     jq -c '{name:.username, password, language:3}' |
     workbenches/workbench server dev cli register
   ```

   注册成功不等于已建角。首次登录、建角、绑定 CID 和入图按[客户端技能](../beidou-pilot-client/SKILL.md)执行。

3. **按测试所需选择一项定向操作。** 先观察原状态，只操作已核对的在线开发角色。`CID=0` 在上游表示广播，工作台拒绝该值。

   | 需要准备的条件 | `workbenches/workbench server dev cli` 后的参数 | 客户端复核 |
   | --- | --- | --- |
   | 物品 | `give WORLD CID item ITEM_ID COUNT` | 背包中对应物品及数量 |
   | 经验 | `give WORLD CID exp POINTS` | 经验、等级是否按预期变化 |
   | 金币 | `give WORLD CID mesos AMOUNT` | 金币前后差值 |
   | 地图 | `give WORLD CID map MAP_ID` | 实际地图 ID 和位置 |

写操作返回 `code=20000` 只确认服务端成功。响应丢失、角色断线或客户端结果不明时，先重新观察，必要时重登入图核对，**不要重复发放**。用 `STATE.md` 保留准备来源、未决操作和其他备注，无需手抄档案可采集的字段。发经验不是精确设级；服务端管理入口不支持直接指定职业或技能。开发服不校验技能前置不足，客户端会在发包前拦截；其他服务端的行为不由此推断。需要分配技能点时交由[客户端技能](../beidou-pilot-client/SKILL.md#技能加点)按授权操作并核对；当前目标是冒险家职业群（含 `1000`/`1001`/`1002` 初学者技能），其他职业群不在本阶段范围，不作绕过。若要验证位移技能，传送只用于准备起点，实际位移仍由客户端施放并观察。完整范围和已知限制见 [CLI 技能加点](../../../docs/CLI.md#技能加点)。

验证 AP 自动分配时使用客户端操作，不用数据库改值代替；参见[客户端技能](../beidou-pilot-client/SKILL.md#ap-自动分配)。

## 精确准备隔离开发服测试角色

当任务测的是**转职之后的行为**（如快速暗器、三转位移）且已授权直接准备隔离 dev 夹具时，别为了验证下游行为逐级练等、走转职任务或尝试清任务道具。先用独立账号创建角色并绑定 CID；若已有空闲、独享、专门用于测试的角色，复用它。测试目标若是升级、转职、加点前置或任务本身，仍走实际游戏流程。常驻服永远不使用 fixture。

用工作台 `close` 关闭**选中的角色**，不用停止整个开发服。预览 [character-fixture](../../../docker/dev-server/character-fixture)；命令中的 `dev/ROLE` 和 `EXACTNAME` 替换为工作台及原版中核对过的名字，`--expect-job` 传该角色当前职业：

```bash
docker/dev-server/character-fixture dev/ROLE --character EXACTNAME --expect-job 0 \
  --level 30 --dex 25 --job 410 \
  --skill 4001344:10 --skill 4100000:5 --skill 4101003:1
```

输出核对正确后，对同一命令附加 `--apply`。工具只选择本机固定 dev Compose 数据库；在事务中匹配账号、CID、世界、精确游戏角色名、当前职业与账号离线状态。改等级会清零经验，不发装备、不生成转职奖励、任务标记或加点历史。所需装备/药品/弹药仍通过开发服 CLI 发放并由原版客户端装备。重登入图核对职业、技能和属性，在角色 `STATE.md` 记录来源；写入失败或结果不明先用新观察核对，不盲目重复。数据库核对成功不代替行为实测。详见[开发服夹具说明](../../../docker/dev-server/README.md#精确准备测试角色)。
