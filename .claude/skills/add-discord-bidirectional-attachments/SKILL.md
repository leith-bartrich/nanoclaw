# Skill: Add Bidirectional File Attachments to Discord

**Prerequisites**: Discord integration must already be set up (see `/add-discord` skill)

**What this adds**:
- **Inbound**: Download and store all Discord attachments (images, PDFs, documents) for agent access
- **Outbound**: Allow agents to send files back to Discord via IPC

---

## Context

By default, Discord integration only handles voice messages (transcribed via Whisper). All other attachments (images, PDFs, documents, archives) are silently ignored. This skill adds full bidirectional file attachment support.

**Storage strategy**:
- Attachments stored in `groups/{group}/attachments/msg-{id}-{timestamp}/`
- Persistent (survives container restarts)
- Timestamp enables age-based cleanup (7 days recommended)
- Agents informed via CLAUDE.md that storage is temporary

---

## Implementation

### 1. Add Attachment Directory Mount

**File**: `src/container-runner.ts`

**Location**: In `buildVolumeMounts()`, after the agent-runner source mount (around line 230)

**Add**:
```typescript
  // Persistent attachment storage (cleaned periodically by agent)
  const attachmentDir = path.join(GROUPS_DIR, group.folder, 'attachments');
  fs.mkdirSync(attachmentDir, { recursive: true });
  mounts.push({
    hostPath: attachmentDir,
    containerPath: '/workspace/attachments',
    readonly: false,
  });
```

**Explanation**: Creates a persistent directory for each group's attachments, mounted at `/workspace/attachments` in containers.

---

### 2. Extend Discord Attachment Handler (Inbound)

**File**: `src/discord.ts`

#### 2a. Add Imports

**Location**: Top of file

**Add**:
```typescript
import {
  AttachmentBuilder,  // Add this to existing discord.js imports
  Client,
  Events,
  GatewayIntentBits,
  TextChannel,
} from 'discord.js';
import fs from 'fs';
import path from 'path';

import {
  ASSISTANT_NAME,
  DISCORD_BOT_TOKEN,
  GROUPS_DIR,  // Add this
  TRIGGER_PATTERN,
} from './config.js';
```

#### 2b. Extend Attachment Processing

**Location**: In `Events.MessageCreate` handler, replace the existing audio-only attachment loop (around lines 88-116)

**Replace**:
```typescript
    // Transcribe audio attachments (voice messages, audio files)
    for (const [, attachment] of message.attachments) {
      if (isAudioContentType(attachment.contentType)) {
        // ... existing audio transcription code ...
      }
    }
```

**With**:
```typescript
    // Process all attachments (audio transcribed inline, others saved to disk)
    const attachmentMetadata: Array<{path: string, name: string, type: string, size: number}> = [];

    for (const [, attachment] of message.attachments) {
      const contentType = attachment.contentType || 'application/octet-stream';

      // Download attachment
      let buffer: Buffer;
      try {
        const response = await fetch(attachment.url);
        if (!response.ok) {
          logger.error({ url: attachment.url, status: response.status }, 'Failed to download attachment');
          continue;
        }
        buffer = Buffer.from(await response.arrayBuffer());
      } catch (err) {
        logger.error({ err, url: attachment.url }, 'Error downloading attachment');
        continue;
      }

      // Special handling for audio (existing transcription path)
      if (isAudioContentType(contentType)) {
        try {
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
        continue; // Audio handled inline, don't save to disk
      }

      // Save non-audio attachments to disk with timestamp
      try {
        const messageId = message.id;
        const timestamp = new Date(message.createdTimestamp).toISOString().replace(/[:.]/g, '-');
        const groupFolder = group.folder;
        const attachmentDir = path.join(GROUPS_DIR, groupFolder, 'attachments', `msg-${messageId}-${timestamp}`);
        fs.mkdirSync(attachmentDir, { recursive: true });

        const sanitizedName = attachment.name || `file-${Date.now()}`;
        const filePath = path.join(attachmentDir, sanitizedName);
        fs.writeFileSync(filePath, buffer);

        attachmentMetadata.push({
          path: `/workspace/attachments/msg-${messageId}-${timestamp}/${sanitizedName}`,
          name: sanitizedName,
          type: contentType,
          size: attachment.size || buffer.length,
        });

        logger.info({ discordJid, filename: sanitizedName, size: buffer.length }, 'Saved attachment');
      } catch (err) {
        logger.error({ err, discordJid }, 'Error saving attachment');
      }
    }

    // Append attachment info to content
    if (attachmentMetadata.length > 0) {
      const attachmentXml = attachmentMetadata.map(a =>
        `<file path="${a.path}" name="${a.name}" type="${a.type}" size="${a.size}"/>`
      ).join('\n    ');

      content = content
        ? `${content}\n  <attachments>\n    ${attachmentXml}\n  </attachments>`
        : `<attachments>\n    ${attachmentXml}\n  </attachments>`;
    }
```

**Explanation**: Downloads all attachment types. Audio is transcribed inline (existing behavior). Non-audio files are saved to disk with metadata embedded in message content as XML.

---

### 3. Add Outbound Attachment Support

#### 3a. Update `sendDiscordMessage()` Signature

**File**: `src/discord.ts`

**Location**: `sendDiscordMessage()` function (around line 191)

**Change signature from**:
```typescript
export async function sendDiscordMessage(
  channelId: string,
  text: string,
): Promise<void>
```

**To**:
```typescript
export async function sendDiscordMessage(
  channelId: string,
  text: string,
  attachmentPath?: string,
): Promise<void>
```

**Then update the function body** (around lines 210-218):

**Replace**:
```typescript
    // Discord has 2000 char limit - split if needed
    const MAX_LENGTH = 2000;
    if (text.length <= MAX_LENGTH) {
      await channel.send(text);
    } else {
      for (let i = 0; i < text.length; i += MAX_LENGTH) {
        await channel.send(text.slice(i, i + MAX_LENGTH));
      }
    }
```

**With**:
```typescript
    // Build message options
    const messageOptions: any = {};

    // Handle text (split if needed)
    const MAX_LENGTH = 2000;
    if (text.length <= MAX_LENGTH) {
      messageOptions.content = text;
    } else {
      // Send all but last chunk
      for (let i = 0; i < text.length; i += MAX_LENGTH) {
        if (i + MAX_LENGTH < text.length) {
          await channel.send(text.slice(i, i + MAX_LENGTH));
        } else {
          messageOptions.content = text.slice(i, i + MAX_LENGTH);
        }
      }
    }

    // Handle attachment
    if (attachmentPath && fs.existsSync(attachmentPath)) {
      const attachment = new AttachmentBuilder(attachmentPath);
      messageOptions.files = [attachment];
      logger.info({ channelId, file: path.basename(attachmentPath) }, 'Sending Discord message with attachment');
    }

    await channel.send(messageOptions);
```

**Explanation**: Extends Discord send to support optional file attachments via `AttachmentBuilder`.

---

### 4. Update Main Router (IPC + sendMessage)

**File**: `src/index.ts`

#### 4a. Add GROUPS_DIR Import

**Location**: Top of file, in config imports

**Add `GROUPS_DIR` to the import list**:
```typescript
import {
  ASSISTANT_NAME,
  DATA_DIR,
  DISCORD_BOT_TOKEN,
  DISCORD_CHANNEL_ID,
  DISCORD_ONLY,
  GROUPS_DIR,  // Add this
  IDLE_TIMEOUT,
  // ... rest of imports
} from './config.js';
```

#### 4b. Update `sendMessage()` Signature

**Location**: `sendMessage()` function (around line 400)

**Change from**:
```typescript
async function sendMessage(jid: string, text: string): Promise<void>
```

**To**:
```typescript
async function sendMessage(jid: string, text: string, attachmentPath?: string): Promise<void>
```

**Then update the Discord routing** (first few lines of the function):

**Replace**:
```typescript
  // Route Discord messages directly (no outgoing queue needed)
  if (jid.startsWith('dc:')) {
    await sendDiscordMessage(jid, text);
    return;
  }
```

**With**:
```typescript
  // Route Discord messages directly (no outgoing queue needed)
  if (jid.startsWith('dc:')) {
    await sendDiscordMessage(jid, text, attachmentPath);
    return;
  }

  // WhatsApp path (no attachment support yet)
  if (attachmentPath) {
    logger.warn({ jid }, 'WhatsApp attachments not implemented, sending text only');
  }
```

#### 4c. Add IPC Handler for `send_attachment`

**Location**: In `processIpcFiles()`, inside the message processing loop (around line 479)

**After the existing `if (data.type === 'message' && ...)` block, add**:

```typescript
              // Handle attachment sends
              if (data.type === 'send_attachment' && data.chatJid && data.filePath) {
                // Authorization check (same as text messages)
                const targetGroup = registeredGroups[data.chatJid];
                if (
                  isMain ||
                  (targetGroup && targetGroup.folder === sourceGroup)
                ) {
                  // Resolve file path (container path → host path)
                  const containerPath = data.filePath;
                  let hostPath: string | undefined;

                  if (containerPath.startsWith('/workspace/group/')) {
                    const relativePath = containerPath.slice('/workspace/group/'.length);
                    hostPath = path.join(GROUPS_DIR, sourceGroup, relativePath);
                  } else if (containerPath.startsWith('/workspace/attachments/')) {
                    const relativePath = containerPath.slice('/workspace/attachments/'.length);
                    hostPath = path.join(GROUPS_DIR, sourceGroup, 'attachments', relativePath);
                  } else {
                    logger.warn({ containerPath, sourceGroup }, 'Invalid attachment path');
                  }

                  if (hostPath && fs.existsSync(hostPath)) {
                    await sendMessage(
                      data.chatJid,
                      data.caption ? `${ASSISTANT_NAME}: ${data.caption}` : '',
                      hostPath,
                    );
                    logger.info(
                      { chatJid: data.chatJid, sourceGroup, file: path.basename(hostPath) },
                      'IPC attachment sent',
                    );
                  } else {
                    logger.warn({ hostPath, sourceGroup }, 'Attachment file not found');
                  }
                } else {
                  logger.warn(
                    { chatJid: data.chatJid, sourceGroup },
                    'Unauthorized send_attachment blocked',
                  );
                }
              }
```

**Explanation**: Adds IPC handler for `send_attachment` type. Resolves container paths to host paths and passes to `sendMessage()`.

---

### 5. Document for Agents

**File**: `groups/global/CLAUDE.md`

**Location**: After the "Your Workspace" section

**Add**:
```markdown
## File Attachments

When users send files in Discord (images, PDFs, documents, etc.), they are automatically downloaded and made available at:

`/workspace/attachments/msg-{messageId}-{timestamp}/{filename}`

The file path is embedded in the message content as XML:
```xml
<attachments>
  <file path="/workspace/attachments/..." name="filename" type="image/png" size="1024"/>
</attachments>
```

**Important**: Attachment storage is temporary and cleaned up weekly. If you need to keep a file long-term:
1. Move it to `/workspace/group/files/` (persistent storage)
2. Document the location for future reference

### Sending Files Back to Discord

To send a file as an attachment:

1. **Create the file** in your workspace (e.g., `/workspace/group/report.pdf`)
2. **Write an IPC message** to trigger the send:

```bash
cat > /workspace/ipc/messages/$(date +%s%N).json << 'EOF'
{
  "type": "send_attachment",
  "chatJid": "dc:1470465009615372379",
  "filePath": "/workspace/group/report.pdf",
  "caption": "Here's the report"
}
EOF
```

**Important**:
- The `filePath` must be the **container path** (starting with `/workspace/group/` or `/workspace/attachments/`)
- The `chatJid` is the Discord channel ID (use `dc:` prefix)
- The `caption` is the text message that accompanies the file (optional)
- Files in `/workspace/attachments/` are temporary — if you created a file there from an inbound attachment and want to send it back, that works too

Voice messages are transcribed automatically and appear as `[Voice: transcript text]` in messages.
```

---

## Build and Restart

```bash
npm run build
systemctl --user restart nanoclaw
```

---

## Verification

### Test Inbound

1. Send an image in Discord
2. Ask agent "what's in this image?"
3. Agent should see `<attachments><file path="/workspace/attachments/..." .../></attachments>` in the message
4. Agent should be able to Read the file and describe it

### Test Outbound

1. Ask agent "create a test report and send it back as a text file"
2. Agent should:
   - Create the file (e.g., `/workspace/group/test-report.txt`)
   - Write IPC JSON to `/workspace/ipc/messages/{timestamp}.json` with `type: send_attachment`
3. Verify file appears in Discord as a downloadable attachment

---

## Cleanup (Optional)

Attachments are stored in `groups/{group}/attachments/msg-{id}-{timestamp}/`. The timestamp enables age-based cleanup.

**Option 1: Manual cleanup (host cron)**
```bash
find /home/leith/nanoclow/checkout/nanoclaw/groups/*/attachments -type d -name "msg-*" -mtime +7 -exec rm -rf {} \;
```

**Option 2: Scheduled task (agent-managed)**

Agents can schedule their own cleanup task:
```bash
# Agent writes IPC to schedule weekly cleanup
cat > /workspace/ipc/tasks/cleanup-attachments.json << 'EOF'
{
  "type": "schedule_task",
  "prompt": "find /workspace/project/groups/*/attachments -type d -name \"msg-*\" -mtime +7 -delete",
  "schedule_type": "cron",
  "schedule_value": "0 0 * * 0",
  "targetJid": "dc:1470465009615372379"
}
EOF
```

---

## Files Modified

| File | Changes |
|------|---------|
| `src/container-runner.ts` | Add persistent attachment directory mount |
| `src/discord.ts` | Add imports (fs, path, GROUPS_DIR, AttachmentBuilder), extend attachment handler, update `sendDiscordMessage()` signature |
| `src/index.ts` | Add GROUPS_DIR import, update `sendMessage()` signature, add IPC handler for `send_attachment` |
| `groups/global/CLAUDE.md` | Document attachment storage and sending workflow |

---

## Architecture Notes

**Inbound Flow**:
```
Discord message with attachment
  → Discord.js fires MessageCreate event
  → src/discord.ts downloads file from Discord CDN
  → Saves to groups/{group}/attachments/msg-{id}-{timestamp}/filename
  → Embeds XML metadata in message content
  → Stores message to SQLite
  → Message loop picks it up and spawns container
  → Agent sees attachment path in message content
```

**Outbound Flow**:
```
Agent creates file in /workspace/group/
  → Agent writes IPC JSON to /workspace/ipc/messages/
  → src/index.ts IPC handler picks it up
  → Resolves container path to host path
  → Calls sendMessage() with attachmentPath
  → sendDiscordMessage() uses AttachmentBuilder
  → File posted to Discord as attachment
```

**Storage**:
- Persistent (not tmpfs/ephemeral)
- Per-group isolation via `groups/{group}/attachments/`
- Timestamp in dirname enables cleanup without DB tracking
- Agent can move important files to `/workspace/group/files/` for long-term storage

---

## Future Enhancements

- Thumbnail generation for images/PDFs
- Size limits (Discord: 25MB max)
- Automatic cleanup task during setup
- WhatsApp attachment support
