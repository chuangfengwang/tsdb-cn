# 64MB 的 `/dev/shm` 撑不住 2GB 的 BM25 缓存：一次 Docker 里 TimescaleDB + pg_textsearch 的死锁复盘

> 一次线上故障，应用侧报的是"数据库连接池耗尽"，查了两轮池/索引都不是真凶，最后发现是
> **pg_textsearch 在 `/dev/shm` 用尽时把后端自锁在 LWLock 上**，只有重启数据库才能恢复。
> 本文把误判路径、取证方法、修复方案和升级时的 API 坑都记下来，方便同样在容器里跑
> TimescaleDB + pg_textsearch 的团队复用。
>
> 环境：PostgreSQL 17 / TimescaleDB 2.28 / pg_textsearch 1.3.1（升级后 1.6.1）/ Docker（默认
> `/dev/shm` 64MB）。

## TL;DR

1. 容器默认 `/dev/shm` 只有 **64MB**，而 `pg_textsearch.memory_limit` 默认 **2GB**。BM25 的
   memtable 缓存要在**动态共享内存（DSM）**里建，这个比例本身是定时炸弹。
2. `/dev/shm` 用尽时，pg_textsearch 的冷建失败处理会**自锁在 LWLock** 上（上游
   [timescale/pg_textsearch#591](https://github.com/timescale/pg_textsearch/issues/591)），之后
   **所有写该 bm25 索引表的语句永久阻塞**在 `tapir_index_lock`，`pg_cancel_backend` 无效，
   **只能重启数据库**。
3. 应用侧看到的是"连接池耗尽 + 请求日志/统计成批丢失"，**业务库毫秒级正常**——因为只有日志库
   被卡住。加连接数、拆池、加索引都治不了；能治的是 `shm_size`、`pg_textsearch.memory_limit`、
   关掉 memtable 缓存，以及升级到 **≥1.6.0**。

---

## 一、症状：应用说"池满了"，数据库说"不关我事"

应用（一个 LLM 网关）每隔一段时间就大量报错，两种形态交替出现：

```text
sqlalchemy.exc.TimeoutError: QueuePool limit of size 20 overflow 0 reached,
connection timed out, timeout 30.00
```

```text
Log request content failed! ... error: TimeoutError
```

而同一进程对**业务库**的查询始终是毫秒级：

```text
2026-12-07 16:20:52,517 INFO sqlalchemy.engine.Engine [cached since 1113s ago] ...
2026-12-07 16:20:52,551 INFO sqlalchemy.engine.Engine ROLLBACK      -- 典型 1~3ms
```

几个关键特征：

- 只有**日志库**（写请求日志、按时间窗聚合统计的那一个库）的读写超时；
- 每次持续几分钟到几小时，**应用重启没用，数据库重启才恢复**；
- 应用 `error.log` 里**只有受害者**：超时的调用栈很完整，但**没有任何一条日志说明是谁占着连接**——
  因为"成功但慢"的查询不会写 error 日志。

## 二、误判路径（以及为什么每条都错）

| 猜测 | 依据 | 为什么不是 |
| --- | --- | --- |
| 连接池太小 | 报错就是 `QueuePool limit reached` | 出事时段线上只有个位数请求在跑；把池从 20 拆成"读 20 + 写 8"后**照旧被打满** |
| 写池被 UI 慢查询挤占 | 读写共用一个池 | 拆池后写池独立，仍然 3 秒拿不到连接（说明拿到的那些连接都不会归还） |
| 缺索引 / 慢查询 | 日志表巨大，列表页要 `count(*)` + 排序 | 补了索引、`EXPLAIN` 也确认走了索引，故障窗口照样出现 |
| 写入太重 | 每个请求 3 次落库 | 就算全丢也不至于把 8 条连接永久占死 |

**最有价值的一步是时间线算术**。同一条错误在不同位置出现的时间差，能反推故障窗口：

```text
14:05:50.215  Stat request failed            ← 第 1 次写入放弃
14:06:50.226  Log request content failed     ← 同一 req_id，60.011s 后
```

两次间隔精确等于 `2 × 30s`（客户端超时 + 重试一次）。也就是说：**这两条写入各自花了 60 秒
排队等连接，期间一次数据库工作都没做**，故障窗口至少从 60 秒前就开始，而且连接一旦拿到就
"再也回不来"。

## 三、转折点：按 `wait_event` 看数据库在等什么

应用的日志永远只有受害者，元凶要去数据库侧找。一条 SQL 就够了：

```sql
SELECT wait_event_type, wait_event, state, count(*) AS conns,
       max(now() - query_start) AS oldest
  FROM pg_stat_activity
 WHERE datname = current_database() AND pid <> pg_backend_pid()
 GROUP BY 1, 2, 3
 ORDER BY 4 DESC;
```

结果非常干净——没有一条在读磁盘、没有一条在等行锁：

| wait_event_type | wait_event | state | conns | oldest |
| --- | --- | --- | --- | --- |
| LWLock | **tapir_registry** | active | 45 | **02:41:20** |
| LWLock | extension | active | 3 | 02:46:00 |
| LWLock | pg_stat_statements | active | 1 | 02:46:07 |

三条结论直接浮出来：

1. `tapir_*` 是 **pg_textsearch（内部代号 Tapir）** 的共享内存锁前缀，不是 TimescaleDB 的；
2. `oldest = 2h41m` —— 这是**一次**持续两小时四十分钟的卡死，而不是几次独立故障；应用日志里的
   "多次事故"其实是同一个坏现场的重演；
3. **LWLock 等待不吃 `pg_cancel_backend`**，所以杀会话、重启应用都没用，只能重启实例。

再补两条旁证：

```sql
SHOW shared_preload_libraries;            -- 确认 pg_textsearch 已加载
SELECT extname, extversion FROM pg_extension WHERE extname = 'pg_textsearch';
SHOW pg_textsearch.memory_limit;          -- 2GB
SHOW pg_textsearch.memtable_cache_enabled;-- on
```

```bash
docker exec <container> df -h /dev/shm     # 64M，已用 49M（76%）
```

## 四、真因：memtable 冷建 + `/dev/shm` 64MB = 自锁

pg_textsearch 是 LSM 结构：写入先进 **memtable**，落盘成 **segment**；查询侧有一个
**memtable 缓存**（`pg_textsearch.memtable_cache_enabled`），首次查询（或缓存被淘汰后）需要
**冷建**，把数据装进**动态共享内存**，上限由 `pg_textsearch.memory_limit` 控制。

```mermaid
flowchart TD
  A[容器 /dev/shm = 64MB] --> B[BM25 查询触发 memtable 缓存冷建]
  C[pg_textsearch.memory_limit = 2GB] --> B
  B --> D{DSM 分配成功?}
  D -- 否 --> E[ERROR: could not resize shared memory segment]
  E --> F[错误处理里继续操作 DSA/dshash<br/>而相关 LWLock 仍握在手上]
  F --> G[后端等自己持有的 LWLock → 永久挂住<br/>pg_cancel_backend 无效]
  G --> H[所有写该 bm25 索引表的 INSERT<br/>排队在 tapir_index_lock]
  H --> I[应用写连接池被占满 → 后续写入全部超时]
```

- 上游缺陷：[timescale/pg_textsearch#591](https://github.com/timescale/pg_textsearch/issues/591)
  （2026-11 报，11 月底关闭），复现条件是"**百万字符级文档写入 + 同时有 BM25 检索**"，
  而我们的"文档"就是请求/响应体正文（含 base64），远超这个量级。
- 为什么 64MB 必然爆：`memory_limit=2GB` 对 `/dev/shm=64MB`，差 **30 倍**。上游建议
  **shm ≥ 2 × memory_limit**。
- 为什么业务库没事：卡的是日志库实例/库里的 bm25 索引表，业务库的连接池与查询完全独立。

## 五、修复：三层，缺一不可

### 1) 容器层：给足 `/dev/shm`（立刻做，成本最低）

```yaml
services:
  tsdb:
    image: ghcr.io/chuangfengwang/timescale-bm25-cn:pg17-v1.2.0
    shm_size: 2g          # 默认 64MB；建议 ≥ 2 × pg_textsearch.memory_limit
```

```bash
# 注意：restart 不会改变 shm 大小，必须"重建容器"
docker compose up -d tsdb
docker inspect -f '{{.HostConfig.ShmSize}}' <container>   # 期望 2147483648
```

> 容器默认 `/dev/shm` 是 64MB，这是本次故障的"土壤"。tmpfs 只按实际用量占用内存，把上限调大
> 本身没有成本。

### 2) GUC 层：把内存上限和 shm 对齐，必要时先关缓存止血

```sql
-- 先看取值类型/生效级别（unit/context 决定要重启还是 reload）
SELECT name, setting, unit, context FROM pg_settings WHERE name LIKE 'pg_textsearch.%';

ALTER SYSTEM SET pg_textsearch.memory_limit = '768MB';        -- 与 shm 2g 配对（2×768 ≤ 2g）
ALTER SYSTEM SET pg_textsearch.memtable_cache_enabled = off;  -- 止血：不再在共享内存里冷建缓存
SELECT pg_reload_conf();
```

`memtable_cache_enabled = off` 的代价是 BM25 查询改为读磁盘段链（会变慢），但不碰会自锁的那条
路径，适合在"来不及升级/调 shm"时先止血。

### 3) 版本层：升级到 pg_textsearch ≥ 1.6.0

缺陷在 ≥1.6.0 修复（本文实测 1.6.1）。升级路径可以先查：

```sql
SELECT * FROM pg_extension_update_paths('pg_textsearch') ORDER BY source, target;
-- 有直达链路时: 装新包 → 重启（让新 .so 生效）→ ALTER EXTENSION pg_textsearch UPDATE TO '1.6.1';
```

顺带确认升级脚本不会重建索引：

```bash
for f in $(pg_config --sharedir)/extension/pg_textsearch--1.3.1--*.sql; do echo "== $f"; \
  grep -nE "REINDEX|CREATE INDEX|ALTER TABLE|DROP INDEX" "$f"; done
```

> **坑：换镜像 ≠ 配置生效。** 这类镜像通常把 `shared_preload_libraries` 等配置写在
> `/docker-entrypoint-initdb.d/*.sql` 里，由 entrypoint 在**首次 initdb 时**执行 `ALTER SYSTEM`
> 落进 `postgresql.auto.conf`。**已有数据卷换新镜像时这些脚本不会重跑**，配置仍是旧的 ——
> 升级后务必手工执行同样的语句并重启：
>
> ```sql
> SELECT name, setting, sourcefile FROM pg_settings
>  WHERE name IN ('shared_preload_libraries', 'pg_textsearch.memory_limit',
>                 'pg_textsearch.memtable_cache_enabled');
> ```
>
> 另外注意 `shared_preload_libraries` 是**列表型**参数，`ALTER SYSTEM SET x = a, b, c` 不要加引号；
> 整体加引号会被当成单个库名写进 auto.conf，重启时直接 FATAL。

### 4) 应用层（可选，但强烈建议）：别让"日志库卡住"变成"请求链路卡住"

即使 DB 侧修好，日志写入仍然不该和请求链路共享失败模式：

- **读写分池**：请求链路的写入用独立小池，UI 读查询再慢也吃不掉写连接；
- **池满快速失败**：`pool_timeout` 设成 3s 级别（远小于语句超时），池满时 3 秒内失败并记日志，
  而不是排队 30s；
- **不重试**：失败只有"池满"和"语句超时"两种，重试都不提高成功率，只会把失败尾巴再拖一个时限
  （实测把一次写入拖到 60s）。日志是 best-effort，宁可丢这一条，也不拖住请求。

## 六、升级到 1.6.x 的两个 API 坑（踩过）

### 坑 1：`bm25_get_current_score()` 变成 planner-only

1.6 把该函数收成 planner 内部占位（扩展 SQL 注释原文：*"The planner hook replaces resjunk ORDER BY
expressions with calls to this function"*）。**在用户 SQL 的 SELECT 列表里直接调用会报错**：

```text
ERROR:  bm25_get_current_score() is planner-only
```

1.6 下取分的公开形态是**就地求值 `<@>` 算子表达式**，planner 会用索引扫描期的缓存得分回填它：

```sql
SELECT b.id,
       (b.payload <@> to_bm25query(:keyword, :index_name)) AS score
  FROM request_body_log b
 WHERE b.log_time >= :start AND b.log_time < :end
 ORDER BY b.payload <@> to_bm25query(:keyword, :index_name)
 LIMIT :top_k;
```

> 注意：这个写法与 pg_textsearch **≥1.6 绑定**。1.3.x 上算子表达式恒为 0，必须用函数取分；
> 回滚数据库时要同步回退取分方式。

### 坑 2：`<@>` **只排序、不过滤**

1.6.1 实测：对一个**不存在**的词做 `ORDER BY payload <@> to_bm25query(...) LIMIT 10`，会返回
10 行候选，每行 `score = 0`；真实命中返回的是**负分**并按相关性排序（如
`-1.1425 / -1.1412 / -1.1339`）。

所以验证"检索是否正常"的判据不是"有没有返回行"，而是**有没有负分**：

```sql
-- 负向对照：期望 negative_hits = 0（候选行数不论）
SELECT count(*) FILTER (WHERE score < 0) AS negative_hits, count(*) AS rows
  FROM (SELECT (b.payload <@> to_bm25query('zzz-nonexistent-token', :index_name)) AS score
          FROM request_body_log b
         WHERE b.log_time >= now() - interval '7 days'
         ORDER BY b.payload <@> to_bm25query('zzz-nonexistent-token', :index_name)
         LIMIT 50) s;
```

应用侧一直用 `score < 0` 过滤假阳性，所以这个"只排序不过滤"的行为不会让用户看到脏结果——
但如果你自己写验证脚本用"命中 0 行"做判据，会永远误报失败。

### 附加坑：`bm25_summarize_index()` 对 hypertable 的**父索引**是空的

```sql
SELECT bm25_summarize_index('idx_bm25_request_body_log_payload');
-- total_docs: 0 / Segments: (none) / on-disk: 8192 bytes
```

不是索引坏了，而是**父表没有存储**（数据都在 chunk 上）。要看真实段状态得传 **chunk 级**索引名：

```sql
SELECT c.relname AS chunk_idx
  FROM pg_index i
  JOIN pg_class c ON c.oid = i.indexrelid
  JOIN pg_am am ON am.oid = c.relam
 WHERE i.indrelid = '_timescaledb_internal.<chunk>'::regclass AND am.amname = 'bm25';
-- 然后: SELECT bm25_summarize_index('<chunk_idx>');
```

## 七、可复用检查清单

**部署/上线前**

- [ ] 容器 `shm_size`（或 `docker run --shm-size`）≥ **2 × `pg_textsearch.memory_limit`**，
      且两者都不是默认值蒙的（默认 64MB vs 2GB）；
- [ ] `shared_preload_libraries` 里包含 `pg_textsearch`（缺了它自定义 GUC 都注册不上）；
- [ ] `pg_textsearch.memory_limit` 与实际数据量、`shm` 匹配；拿不准就先
      `memtable_cache_enabled = off`；
- [ ] 验证 `/dev/shm` 在检索/写入高峰的实际使用率，而不只看空闲值。

**运行期监控**

- [ ] 对 `wait_event LIKE 'tapir%'` 的后端数告警（> 0 即在危险区）；
- [ ] `/dev/shm` 使用率 > 80% 告警；
- [ ] 日志里 grep `could not resize shared memory segment`（注意容器日志可能走 stdout，
      不在 `$PGDATA/pg_log` 里）。

**故障时**

- [ ] 应用侧超时的时间差先算一遍（`2 × timeout` 说明在排队而不是在跑语句）；
- [ ] `pg_stat_activity` 按 `wait_event` 聚合，看是不是 `tapir_*`；
- [ ] 确认是 LWLock 等待 → 别再浪费时间杀会话/重启应用，**直接重启数据库**；
- [ ] 重启前把现场存下来（`pg_stat_activity`、`df -h /dev/shm`、`SHOW pg_textsearch.*`）。

**升级后**

- [ ] `bm25_get_current_score()` 的使用点全部改成 `<@>` 算子表达式（1.6 破坏性变更）；
- [ ] 用"负分对照"验证检索，而不是"命中行数"；
- [ ] 关键词检索真实跑一次（带时间窗），并抽一条最近数据用其特征词验证能召回。

## 八、复盘：几条可迁移的经验

1. **"连接池耗尽"几乎从来不是池的问题。** 池是症状的放大器，不是原因。先问"谁占着连接不还"，
   而不是"是不是该加连接"。
2. **应用日志里只有受害者。** 元凶要去数据库的 `wait_event` 找；`LWLock` 类等待尤其要注意——
   它不吃 `pg_cancel_backend`，表现为"永远不超时、只能重启"。
3. **时间是信息。** 超时日志之间的固定间隔（30s / 60s / 2×timeout）能直接算出故障窗口与重试次数。
4. **读/写分离 + 快速失败 + 不重试**，比"加大池"更可靠：它把"DB 挂了"限制成"这类数据丢几条"，
   而不是"整个请求链路跟着卡"。
5. **上游 issue 值得先搜。** 本次的根因、复现条件、绕过方式（`memtable_cache_enabled=off`、
   `shm ≥ 2 × memory_limit`）全部来自 pg_textsearch 的 issue #591。

---

## 附录：本文用到的取证 SQL

```sql
-- 1) 谁在等什么（先看这个）
SELECT wait_event_type, wait_event, state, count(*), max(now() - query_start)
  FROM pg_stat_activity
 WHERE datname = current_database() AND pid <> pg_backend_pid()
 GROUP BY 1, 2, 3 ORDER BY 4 DESC;

-- 2) 逐个后端的明细（含被谁阻塞）
SELECT pid, state, now() - query_start AS query_age, now() - xact_start AS xact_age,
       wait_event_type, wait_event, pg_blocking_pids(pid),
       left(regexp_replace(query, '\s+', ' ', 'g'), 160) AS q
  FROM pg_stat_activity
 WHERE datname = current_database() AND pid <> pg_backend_pid()
 ORDER BY CASE WHEN wait_event LIKE 'tapir%' THEN 0
               WHEN state LIKE 'idle in transaction%' THEN 1
               WHEN state = 'active' THEN 2 ELSE 3 END,
          query_age DESC NULLS LAST;

-- 3) hypertable 体积要看 chunk，父表没有存储
SELECT hypertable_name,
       pg_size_pretty(hypertable_size(format('%I.%I', hypertable_schema, hypertable_name)::regclass))
  FROM timescaledb_information.hypertables;

-- 4) 每个 chunk 是否都有 bm25 索引、是否已压缩
SELECT ch.chunk_name, ch.is_compressed,
       (SELECT count(*) FROM pg_index i
          JOIN pg_class c ON c.oid = i.indexrelid
          JOIN pg_am am ON am.oid = c.relam
         WHERE i.indrelid = format('%I.%I', ch.chunk_schema, ch.chunk_name)::regclass
           AND am.amname = 'bm25') AS bm25_idx
  FROM timescaledb_information.chunks ch
 WHERE ch.hypertable_name = 'request_body_log'
 ORDER BY ch.range_start DESC;
```

> 表名/字段名与本文示例一致即可套用；换成你自己的 bm25 索引名时注意：`to_bm25query()` 的第二个
> 参数是**索引名**，不是表名。
