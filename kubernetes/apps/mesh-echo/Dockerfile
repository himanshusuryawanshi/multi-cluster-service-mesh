FROM python:3.12-alpine
WORKDIR /app
COPY app.py /app/app.py
RUN chmod 0644 /app/app.py
# runs as non-root by default on alpine python images? explicit for clarity:
USER 1000
ENV PORT=8080
EXPOSE 8080
CMD ["python", "/app/app.py"]
