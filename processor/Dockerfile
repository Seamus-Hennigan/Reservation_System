FROM python:3.13-slim

ENV PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1

WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY --chmod=0644 processor.py .

# Run as an unprivileged user; the processor needs no files of its own.
RUN useradd --system --no-create-home processor
USER processor

CMD ["python", "processor.py"]
