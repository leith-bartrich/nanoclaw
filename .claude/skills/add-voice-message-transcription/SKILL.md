---
name: add-voice-message-transcription
description: Add voice message transcription to Discord channels using a self-hosted Whisper container. Requires Discord integration to already be set up (see /add-discord).
---

# Add Voice Message Transcription

This skill adds automatic voice message transcription for Discord channels using a self-hosted Whisper ASR container. When users send voice messages in Discord, they're transcribed to text and the agent can read and respond to the content.

**No API keys needed.** Transcription runs locally via Docker — free, private, no per-request cost.

**Prerequisite:** Discord integration must already be set up (see `/add-discord` skill).

---

## Implementation

### Step 1: Deploy Whisper Container

Add a `whisper` service to `docker-compose.yml` in the project root (create the file if it doesn't exist):

```yaml
# NanoClaw service dependencies
# Usage: docker compose up -d

services:
  whisper:
    image: onerahmet/openai-whisper-asr-webservice:latest
    container_name: whisper
    ports:
      - "9000:9000"
    environment:
      - ASR_MODEL=base
      - ASR_ENGINE=faster_whisper
    restart: unless-stopped
```

Start it:

```bash
docker compose up -d
```

Verify the API is responding:

```bash
curl -s -o /dev/null -w "%{http_code}" "http://localhost:9000/docs"
# Should return 200
```

**Note:** The `:latest` tag supports both amd64 and arm64. For GPU acceleration on x86, use `:latest-gpu` instead and add the `deploy.resources.reservations.devices` block for GPU access.

**Model options:** `base` is a good default (~1s transcription for 30s audio). For better accuracy use `small` or `medium` (slower, more memory). Set via `ASR_MODEL` env var.

### Step 2: Add Config

Read `src/config.ts` and add the Whisper URL config:

```typescript
// Voice transcription (self-hosted Whisper API)
export const WHISPER_URL = process.env.WHISPER_URL || 'http://localhost:9000';
```

### Step 3: Create Transcription Module

Create `src/transcription.ts`:

```typescript
/**
 * Voice message transcription via self-hosted Whisper API
 */

import { WHISPER_URL } from './config.js';
import { logger } from './logger.js';

/**
 * Transcribe an audio buffer using the Whisper ASR webservice.
 * Returns the transcribed text, or null if transcription fails.
 */
export async function transcribeAudio(
  audioBuffer: Buffer,
  filename: string,
): Promise<string | null> {
  try {
    const formData = new FormData();
    formData.append(
      'audio_file',
      new Blob([audioBuffer]),
      filename,
    );

    const url = `${WHISPER_URL}/asr?task=transcribe&output=txt`;
    const response = await fetch(url, {
      method: 'POST',
      body: formData,
    });

    if (!response.ok) {
      logger.error(
        { status: response.status, url },
        'Whisper API returned error',
      );
      return null;
    }

    const text = await response.text();
    return text.trim() || null;
  } catch (err) {
    logger.error({ err }, 'Whisper transcription failed');
    return null;
  }
}

/**
 * Check if a content type is an audio format.
 */
export function isAudioContentType(contentType: string | null | undefined): boolean {
  if (!contentType) return false;
  return contentType.startsWith('audio/');
}
```

### Step 4: Update Discord Handler

Read `src/discord.ts` and make these changes:

**4a. Add import** after the existing config imports:

```typescript
import { isAudioContentType, transcribeAudio } from './transcription.js';
```

**4b. Add transcription logic** in the `Events.MessageCreate` handler, after the registration check (`if (!group) return;`) and before `storeMessageDirect()`:

```typescript
    // Transcribe audio attachments (voice messages, audio files)
    for (const [, attachment] of message.attachments) {
      if (isAudioContentType(attachment.contentType)) {
        try {
          const response = await fetch(attachment.url);
          if (!response.ok) {
            logger.error({ url: attachment.url, status: response.status }, 'Failed to download audio');
            continue;
          }
          const buffer = Buffer.from(await response.arrayBuffer());
          const transcript = await transcribeAudio(buffer, attachment.name || 'voice.ogg');
          if (transcript) {
            content = content
              ? `${content}\n[Voice: ${transcript}]`
              : `[Voice: ${transcript}]`;
            logger.info({ discordJid, length: transcript.length }, 'Transcribed voice message');
          } else {
            content = content
              ? `${content}\n[Voice message - transcription unavailable]`
              : '[Voice message - transcription unavailable]';
          }
        } catch (err) {
          logger.error({ err, discordJid }, 'Voice transcription error');
          content = content
            ? `${content}\n[Voice message - transcription failed]`
            : '[Voice message - transcription failed]';
        }
      }
    }

    // Skip empty messages (no text, no transcription)
    if (!content) return;
```

### Step 5: Build and Restart

```bash
npm run build
systemctl --user restart nanoclaw  # Linux
# or: launchctl kickstart -k gui/$(id -u)/com.nanoclaw  # macOS
```

### Step 6: Test

1. Send a voice message in a registered Discord channel
2. The agent should receive `[Voice: <transcribed text>]` and respond naturally
3. Check whisper logs: `docker logs whisper --tail 10`

---

## How It Works

1. Discord voice message arrives as an audio file attachment
2. `discord.ts` detects audio via `contentType`
3. Downloads audio from Discord CDN (HTTP GET)
4. POSTs to local Whisper container (`/asr?task=transcribe&output=txt`)
5. Stores as `[Voice: transcribed text]` in the content column
6. Message loop picks it up — agent sees regular text

No database schema changes. No new npm dependencies. The agent doesn't know it was a voice message — it just sees text.

---

## Configuration

| Variable | Default | Description |
|----------|---------|-------------|
| `WHISPER_URL` | `http://localhost:9000` | URL of the Whisper ASR webservice |

### Whisper Model Selection

Set via `ASR_MODEL` in `docker-compose.yml`:

| Model | Size | Speed | Accuracy |
|-------|------|-------|----------|
| `tiny` | 39M | Fastest | Lower |
| `base` | 74M | Fast | Good (default) |
| `small` | 244M | Medium | Better |
| `medium` | 769M | Slower | Best |

---

## Troubleshooting

### Voice messages show as blank
The Discord handler wasn't updated. Verify `src/discord.ts` has the attachment loop and transcription import.

### "Transcription unavailable" on every message
- Check whisper container: `docker ps | grep whisper`
- Check reachability: `curl http://localhost:9000/docs`
- Check logs: `docker logs whisper`

### Container won't start on ARM
Use `:latest` tag (not `:latest-gpu`). The GPU image is x86-only.

---

## Removing

1. Remove the attachment transcription loop from `src/discord.ts`
2. Remove the `transcription.js` import from `src/discord.ts`
3. Delete `src/transcription.ts`
4. Remove `WHISPER_URL` from `src/config.ts`
5. Stop container: `docker compose down`
6. Rebuild: `npm run build`
