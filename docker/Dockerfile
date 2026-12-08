# 基础镜像：TimescaleDB HA PG17 (基于 Ubuntu)
# 用 digest 锁定多架构 index, 保证可重复构建; 升级基础镜像时同时更新 tag 和 digest
# (digest 见 Docker Hub 的 Tags 页面, 要取 index 的 digest 而不是某个架构的;
#  podman pull / podman image inspect 显示的是单架构 manifest 的 digest, 不能直接用)
FROM docker.io/timescale/timescaledb-ha:pg17@sha256:f09d991a2f87d1a2d8e91aaa552e53a850bd41bca601cdf14a79e14a246b9bdd

USER root

# ----------------------------------------------------------
# 版本锁定 (ARG 只在构建期有效, 不会留在最终镜像的环境变量里)
# ----------------------------------------------------------
# SCWS 版本 (本地 dep-src 中的源码包)
ARG SCWS_VERSION=1.2.3
# 下面三个可以是 tag 或 commit, 默认钉在已实测过的 commit 上;
# 如需改用正式发布版可换成 tag (代码与当前 commit 不同): zhparser v2.3 / pg_jieba v2.0.1
ARG ZHPARSER_REF=21ee29212e9f3b3c34bafb096e184f26c84111b5
ARG PG_JIEBA_REF=d0ffac8028328b2566a889ff4db3d74ba63d1b42
ARG PG_TEXTSEARCH_REF=v1.6.1

# ----------------------------------------------------------
# 1. 编译安装 SCWS / zhparser / pg_jieba / pg_textsearch
# ----------------------------------------------------------
# 编译工具链 (build-essential + postgresql-server-dev-17 会带入 LLVM/clang, 约 800MB) 必须在
# 同一个 RUN 里安装和卸载才能真正减小镜像: 分成多个 RUN 时, 卸载只是在上一层之上标记删除,
# 文件仍留在镜像里。
# postgresql-server-dev-17: 编译 PG 扩展必备, 基础镜像里没有 (不含 postgres.h 和完整 pgxs);
#   版本锁定为与镜像内 postgresql-17 相同, 避免 apt 顺带升级 PG 小版本
# cmake: 编译 pg_jieba 必备; git: 拉取源码
COPY dep-src/scws-${SCWS_VERSION}.tar.bz2 /tmp/scws.tar.bz2
RUN set -eux; export DEBIAN_FRONTEND=noninteractive; \
    pg_deb_ver="$(dpkg-query -W -f='${Version}' postgresql-17)"; \
    apt-get update; \
    apt-get install -y --no-install-recommends \
        build-essential \
        cmake \
        git \
        "postgresql-server-dev-17=${pg_deb_ver}"; \
    # 只拉取指定 tag/commit 的文件, 不下载完整历史; 参数: 目录 仓库地址 tag或commit
    fetch() { mkdir "$1"; cd "$1"; git init -q; git remote add origin "$2"; git fetch -q --depth 1 origin "$3"; git checkout -q --detach FETCH_HEAD; }; \
    # 2. SCWS (方案 A: 基于词典的分词 所用的分词库)
    tar xjf /tmp/scws.tar.bz2 -C /tmp; \
    cd "/tmp/scws-${SCWS_VERSION}"; \
    ./configure --prefix=/usr/local; \
    make -j"$(nproc)"; \
    make install; \
    ldconfig; \
    # 3. zhparser (方案 A: 基于词典的分词)
    fetch /tmp/zhparser https://github.com/amutu/zhparser.git "${ZHPARSER_REF}"; \
    make -j"$(nproc)"; \
    make install; \
    # 4. pg_jieba (方案 B: 基于 HMM/结巴算法的分词). cppjieba 子模块跟随上面锁定的 commit
    fetch /tmp/pg_jieba https://github.com/jaiminpan/pg_jieba.git "${PG_JIEBA_REF}"; \
    git submodule update --init --recursive; \
    mkdir build; \
    cd build; \
    cmake -DPostgreSQL_TYPE_INCLUDE_DIR=/usr/include/postgresql/17/server -DPostgreSQL_INCLUDE_DIR=/usr/include/postgresql ..; \
    make -j"$(nproc)"; \
    make install; \
    # 5. pg_textsearch (BM25 相关性算法). 基础镜像自带 1.6.0, 这里原地覆盖为新版本
    fetch /tmp/pg_textsearch https://github.com/timescale/pg_textsearch.git "${PG_TEXTSEARCH_REF}"; \
    make -j"$(nproc)"; \
    make install; \
    # 6. 清理: 卸载编译工具, 删除源码和 apt 缓存
    cd /; \
    rm -rf /tmp/scws.tar.bz2 "/tmp/scws-${SCWS_VERSION}" /tmp/zhparser /tmp/pg_jieba /tmp/pg_textsearch; \
    apt-get purge -y --auto-remove build-essential cmake git postgresql-server-dev-17; \
    rm -rf /var/lib/apt/lists/*

# ----------------------------------------------------------
# 7. 配置默认加载的扩展和参数. 通过 Init 脚本启用 pg_textsearch, zhparser, pg_jieba 库
# ----------------------------------------------------------
COPY initdb/020_init_search_config.sql /docker-entrypoint-initdb.d/

# 切换回 postgres 用户 (HA 镜像运行要求)
USER postgres
