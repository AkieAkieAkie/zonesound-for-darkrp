FROM python:3.12-slim

# Installer dépendances système + Chromium pour extraction cookies
RUN apt-get update && apt-get install -y --no-install-recommends \
    ffmpeg curl unzip ca-certificates \
    chromium chromium-driver \
    && rm -rf /var/lib/apt/lists/*

# Deno pour yt-dlp (JS runtime YouTube)
RUN curl -fsSL https://deno.land/install.sh | sh

ENV PATH="/root/.deno/bin:${PATH}"
# D'indiquer à yt-dlp où trouver Chromium
ENV CHROME_BIN=/usr/bin/chromium
ENV CHROMIUM_BIN=/usr/bin/chromium

WORKDIR /app

COPY requirements.txt resolver.py ./

RUN pip install --no-cache-dir -r requirements.txt

EXPOSE 8765

CMD ["python", "resolver.py"]