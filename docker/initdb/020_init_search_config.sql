-- 默认加载的扩展和参数 (由 HA 镜像的 entrypoint 在首次 initdb 时执行)
-- 注意: 已有数据卷升级到新镜像时不会重复执行, 需要手动执行同样的语句并重启实例
-- 注意: shared_preload_libraries 的值不要加引号. 它是列表型参数, 用字符串常量整体赋值时
-- ALTER SYSTEM 会把整串当成一个元素加双引号写入 postgresql.auto.conf, 启动时被当成单个库名而 FATAL
ALTER SYSTEM SET shared_preload_libraries = pg_stat_statements, timescaledb, pg_textsearch, zhparser, pg_jieba;
ALTER SYSTEM SET "zhparser.dict_in_memory" = 'on';
