FROM python:3.13-alpine

RUN pip install --no-cache-dir "flask>=3,<4"

COPY app.py /srv/app.py

ENV STATIC_DIR=/srv/dashboard \
    INBOX_DIR=/inbox \
    NEEDS_DIR=/needs-attention

EXPOSE 8080

CMD ["python", "/srv/app.py"]