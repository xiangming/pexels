# 只装 requirements.lock 里锁死的版本；用非 root 运行，进程在只读根文件系统里跑。
FROM python:3.12-slim

ENV PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1

WORKDIR /app

COPY requirements.lock .
RUN python -m pip install --no-cache-dir -r requirements.lock \
    && useradd --system --uid 10001 --no-create-home --shell /usr/sbin/nologin app

# .dockerignore 已经排掉了 .venv / __pycache__ / 测试缓存
COPY --chown=10001:10001 . .

USER 10001

EXPOSE 8000

# 服务只读 Pexels 的 JSON，不写磁盘；健康检查只看 /health
HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
    CMD python -c "import urllib.request,sys; sys.exit(0 if urllib.request.urlopen('http://127.0.0.1:8000/health', timeout=3).status == 200 else 1)"

CMD ["python", "run.py"]
