FROM python:3.12-slim

# Dépendances système (aucun navigateur : cookies exportés manuellement)
RUN apt-get update && apt-get install -y --no-install-recommends \
    ffmpeg curl unzip ca-certificates \
    && rm -rf /var/lib/apt/lists/*

# Deno pour yt-dlp (JS runtime YouTube)
RUN curl -fsSL https://deno.land/install.sh | sh

ENV PATH="/root/.deno/bin:${PATH}"

WORKDIR /app

COPY requirements.txt resolver.py cookie_support.py ./

RUN pip install --no-cache-dir -r requirements.txt

EXPOSE 8765

CMD ["python", "resolver.py"]