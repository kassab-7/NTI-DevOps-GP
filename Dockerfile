FROM python:3.12-slim

ENV PYTHONUNBUFFERED=1 \
    WEB_CONCURRENCY=3

WORKDIR /app

RUN useradd --system --uid 10001 appuser

COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY app.py db.py ./

USER appuser
EXPOSE 3000

CMD ["gunicorn", "--bind", "0.0.0.0:3000", "app:app"]
