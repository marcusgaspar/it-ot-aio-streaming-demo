# Imagem unica das ferramentas da demo (build na nuvem por aio/35-apps.sh:  az acr build -r <acr> -t <empresa>-demo-tools:1 tools/)
FROM python:3.12-slim
WORKDIR /app
RUN apt-get update && apt-get install -y --no-install-recommends protobuf-compiler curl && rm -rf /var/lib/apt/lists/*
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
RUN curl -fsSL -o sparkplug_b.proto https://raw.githubusercontent.com/eclipse-tahu/tahu/master/sparkplug_b/sparkplug_b.proto \
 && protoc --python_out=. sparkplug_b.proto
COPY *.py ./
ENTRYPOINT ["python"]
