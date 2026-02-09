---
name: add-discord
description: Add Discord as a channel. Can replace WhatsApp entirely or run alongside it. Supports multiple Discord channels — each gets its own isolated group.
---

# Add Discord Channel

This skill adds Discord support to NanoClaw. Users can choose to:

1. **Replace WhatsApp** - Use Discord as the only messaging channel
2. **Add alongside WhatsApp** - Both channels active

The bot connects to Discord and listens on **all registered channels** in the server. Each channel maps to a separate NanoClaw group with isolated filesystem and memory. The first channel can be auto-registered via `DISCORD_CHANNEL_ID` env var; additional channels are registered in the database.

## Prerequisites

### 1. Install Dependencies

```bash
npm install discord.js dotenv
```

- `discord.js` — Official Discord API library (WebSocket-based, not polling)
- `dotenv` — Loads `.env` file into `process.env`

If `dotenv` is already installed (e.g., from another skill), npm will skip it.

### 2. Create Discord Bot

Tell the user:

> I need you to create a Discord bot:
>
> 1. Go to https://discord.com/developers/applications
> 2. Click **New Application**, give it a name (e.g., "NanoClaw Assistant")
> 3. Go to **Bot** in the left sidebar
> 4. Click **Reset Token** and copy the bot token
> 5. Under **Privileged Gateway Intents**, enable:
>    - **Message Content Intent** (required to read message text)
> 6. Go to **OAuth2** > **URL Generator**
>    - Select scope: **bot**
>    - Select permissions: **Send Messages**, **Read Message History**, **View Channels**
>    - Copy the generated URL and open it to invite the bot to your server

Wait for user to provide the bot token.

### 3. Get Channel ID (for initial channel)

Tell the user:

> To get your Discord channel ID:
>
> 1. Open Discord Settings > Advanced > Enable **Developer Mode**
> 2. Right-click the channel you want the bot to listen on
> 3. Click **Copy Channel ID**
>
> The ID looks like `1234567890123456789`.

This is for the initial channel. Additional channels can be added later without restarting — just register them in the database.

## Questions to Ask

Before making changes, ask:

1. **Mode**: Replace WhatsApp or add alongside it?
   - If replace: Set `DISCORD_ONLY=true`
   - If alongside: Both will run

2. **Channel name**: What should this channel be called in NanoClaw? (Used for group registration, defaults to "Discord Channel")

## Implementation

### Step 1: Update Configuration

Read `src/config.ts` and add Discord config exports at the end:

```typescript
// Discord configuration (optional — only used if DISCORD_BOT_TOKEN is set)
export const DISCORD_BOT_TOKEN = process.env.DISCORD_BOT_TOKEN || '';
export const DISCORD_CHANNEL_ID = process.env.DISCORD_CHANNEL_ID || '';
export const DISCORD_ONLY = process.env.DISCORD_ONLY === 'true';
```

`DISCORD_CHANNEL_ID` is optional — it auto-registers the first channel on startup. Additional channels are registered in the database and picked up automatically.

### Step 2: Add storeMessageDirect to Database

Read `src/db.ts` and check if `storeMessageDirect` already exists (it will if Telegram was added first). If it does NOT exist, add it near the `storeMessage` function:

```typescript
/**
 * Store a message directly (for non-WhatsApp channels that don't use Baileys proto).
 */
export function storeMessageDirect(msg: {
  id: string;
  chat_jid: string;
  sender: string;
  sender_name: string;
  content: string;
  timestamp: string;
  is_from_me: boolean;
}): void {
  db.prepare(
    `INSERT OR REPLACE INTO messages (id, chat_jid, sender, sender_name, content, timestamp, is_from_me) VALUES (?, ?, ?, ?, ?, ?, ?)`,
  ).run(
    msg.id,
    msg.chat_jid,
    msg.sender,
    msg.sender_name,
    msg.content,
    msg.timestamp,
    msg.is_from_me ? 1 : 0,
  );
}
```

This uses the existing `db` instance from `db.ts`. No additional imports needed.

### Step 3: Create Discord Module

Create `src/discord.ts`. The Discord module stores incoming messages to the database. It does NOT call the agent directly — the existing `startMessageLoop()` in `src/index.ts` polls all registered group JIDs and picks up Discord messages automatically.

The bot listens on **all channels** in the server but only processes messages from channels registered in the database.

```typescript
/**
 * Discord Integration
 *
 * Connects to Discord and listens on all registered channels.
 * Messages are stored to the database and picked up by the message loop.
 */

import {
  Client,
  Events,
  GatewayIntentBits,
  TextChannel,
} from 'discord.js';

import {
  ASSISTANT_NAME,
  DISCORD_BOT_TOKEN,
  TRIGGER_PATTERN,
} from './config.js';
import {
  getAllRegisteredGroups,
  storeChatMetadata,
  storeMessageDirect,
} from './db.js';
import { logger } from './logger.js';

let client: Client | null = null;
let isReady = false;

export async function connectDiscord(): Promise<void> {
  if (!DISCORD_BOT_TOKEN) {
    logger.warn('DISCORD_BOT_TOKEN not set - Discord integration disabled');
    return;
  }

  client = new Client({
    intents: [
      GatewayIntentBits.Guilds,
      GatewayIntentBits.GuildMessages,
      GatewayIntentBits.MessageContent,
      GatewayIntentBits.DirectMessages,
    ],
  });

  client.once(Events.ClientReady, (readyClient) => {
    isReady = true;
    logger.info({ user: readyClient.user.tag }, 'Discord bot connected');
    console.log(`  Discord bot: ${readyClient.user.tag}`);
    console.log(`  Listening on all registered dc: channels\n`);
  });

  client.on(Events.MessageCreate, async (message) => {
    // Ignore bot messages
    if (message.author.bot) return;

    const discordJid = `dc:${message.channelId}`;
    const timestamp = message.createdAt.toISOString();
    const senderName = message.author.displayName || message.author.username;
    const sender = message.author.id;
    const msgId = message.id;

    let content = message.content || '';

    // If bot is @mentioned, translate to trigger pattern
    if (message.mentions.has(client!.user!)) {
      if (!TRIGGER_PATTERN.test(content)) {
        content = `@${ASSISTANT_NAME} ${content}`;
      }
    }

    // Store chat metadata for discovery
    storeChatMetadata(discordJid, timestamp, 'Discord Channel');

    // Check if this channel is registered
    const registeredGroups = getAllRegisteredGroups();
    const group = registeredGroups[discordJid];

    if (!group) {
      logger.debug({ discordJid }, 'Message from unregistered Discord channel');
      return;
    }

    // Store message - message loop will pick it up
    storeMessageDirect({
      id: msgId,
      chat_jid: discordJid,
      sender,
      sender_name: senderName,
      content,
      timestamp,
      is_from_me: false,
    });

    logger.info({ discordJid, sender: senderName }, 'Discord message stored');
  });

  client.on('error', (err) => {
    logger.error({ err }, 'Discord client error');
  });

  await client.login(DISCORD_BOT_TOKEN);
}

export async function sendDiscordMessage(
  channelId: string,
  text: string,
): Promise<void> {
  if (!client || !isReady) {
    logger.warn('Discord client not ready');
    return;
  }

  try {
    // Strip dc: prefix if present
    const numericId = channelId.replace(/^dc:/, '');
    const channel = await client.channels.fetch(numericId);

    if (!channel || !(channel instanceof TextChannel)) {
      logger.error({ channelId }, 'Discord channel not found or not a text channel');
      return;
    }

    // Discord has 2000 char limit - split if needed
    const MAX_LENGTH = 2000;
    if (text.length <= MAX_LENGTH) {
      await channel.send(text);
    } else {
      for (let i = 0; i < text.length; i += MAX_LENGTH) {
        await channel.send(text.slice(i, i + MAX_LENGTH));
      }
    }
    logger.info({ channelId, length: text.length }, 'Discord message sent');
  } catch (err) {
    logger.error({ channelId, err }, 'Failed to send Discord message');
  }
}

export async function setDiscordTyping(channelId: string): Promise<void> {
  if (!client || !isReady) return;

  try {
    const numericId = channelId.replace(/^dc:/, '');
    const channel = await client.channels.fetch(numericId);
    if (channel instanceof TextChannel) {
      await channel.sendTyping();
    }
  } catch (err) {
    logger.debug({ channelId, err }, 'Failed to send Discord typing indicator');
  }
}

export function isDiscordConnected(): boolean {
  return isReady;
}

export function stopDiscord(): void {
  if (client) {
    client.destroy();
    client = null;
    isReady = false;
    logger.info('Discord client stopped');
  }
}
```

Key design points:
- Uses WebSocket gateway (not polling)
- Listens on all channels, filters by database registration
- 2000 char message limit (auto-split)
- No non-text message handlers (text only)
- No `/chatid` or `/ping` commands (channel ID obtained via Developer Mode)

### Step 4: Update Main Application

Modify `src/index.ts` with these changes:

**4a. Add dotenv import** at the very top of the file (line 1), before all other imports. Skip if already present:

```typescript
import 'dotenv/config';
```

**4b. Add Discord config imports** to the existing import from `'./config.js'`. Add `DISCORD_BOT_TOKEN`, `DISCORD_CHANNEL_ID`, `DISCORD_ONLY` to the destructured imports.

**4c. Add Discord function imports** after the existing imports:

```typescript
import {
  connectDiscord,
  sendDiscordMessage,
  setDiscordTyping,
  stopDiscord,
} from './discord.js';
```

**4d. Update `setTyping` function** — add `dc:` routing at the beginning of the function body, before the existing WhatsApp `try` block:

```typescript
  // Route Discord typing indicators
  if (jid.startsWith('dc:')) {
    if (isTyping) await setDiscordTyping(jid);
    return;
  }
```

If Telegram's `tg:` routing is already there, add the `dc:` block in the same pattern.

**4e. Update `sendMessage` function** — add `dc:` routing at the beginning, before the WhatsApp `if (!waConnected)` check:

```typescript
  // Route Discord messages directly (no outgoing queue needed)
  if (jid.startsWith('dc:')) {
    await sendDiscordMessage(jid, text);
    return;
  }
```

**4f. Update `getAvailableGroups` function** — modify the `.filter()` to include `dc:` JIDs:

```typescript
.filter((c) => c.jid !== '__group_sync__' && (c.jid.endsWith('@g.us') || c.jid.startsWith('dc:')))
```

If Telegram is already present, add `|| c.jid.startsWith('dc:')` to the existing filter.

**4g. Update `main()` function** — four changes:

1. Add `stopDiscord()` in the shutdown handler:
```typescript
  const shutdown = async (signal: string) => {
    logger.info({ signal }, 'Shutdown signal received');
    stopDiscord();
    await queue.shutdown(10000);
    process.exit(0);
  };
```

2. Start Discord bot (only requires `DISCORD_BOT_TOKEN`):
```typescript
  // Start Discord bot if configured (independent of WhatsApp)
  if (DISCORD_BOT_TOKEN) {
    await connectDiscord();

    // Auto-register initial Discord channel if configured and not already registered
    if (DISCORD_CHANNEL_ID) {
      const jid = `dc:${DISCORD_CHANNEL_ID}`;
      const groups = getAllRegisteredGroups();
      if (!groups[jid]) {
        setRegisteredGroup(jid, {
          name: 'Discord Channel',
          folder: MAIN_GROUP_FOLDER,
          trigger: `@${ASSISTANT_NAME}`,
          added_at: new Date().toISOString(),
          requiresTrigger: false,
        });
        logger.info({ jid }, 'Auto-registered Discord channel from DISCORD_CHANNEL_ID env var');
      }
    }
  }
```

3. Wrap `connectWhatsApp()` in a `DISCORD_ONLY` conditional:
```typescript
  if (!DISCORD_ONLY) {
    await connectWhatsApp();
  } else {
    // Discord-only mode: start all services that WhatsApp's connection.open normally starts
    startSchedulerLoop({
      registeredGroups: () => registeredGroups,
      getSessions: () => sessions,
      queue,
      onProcess: (groupJid, proc, containerName, groupFolder) =>
        queue.registerProcess(groupJid, proc, containerName, groupFolder),
      sendMessage,
      assistantName: ASSISTANT_NAME,
    });
    startIpcWatcher();
    queue.setProcessMessagesFn(processGroupMessages);
    recoverPendingMessages();
    startMessageLoop();
    logger.info(
      `NanoClaw running (Discord-only, trigger: @${ASSISTANT_NAME})`,
    );
  }
```

If a `TELEGRAM_ONLY` check already exists, merge: `if (!DISCORD_ONLY && !TELEGRAM_ONLY)`.

### Step 5: Update Environment

Add to `.env`:

```bash
DISCORD_BOT_TOKEN=YOUR_BOT_TOKEN_HERE

# Optional: auto-registers this channel as main group on first startup
DISCORD_CHANNEL_ID=YOUR_CHANNEL_ID_HERE

# Optional: Set to "true" to disable WhatsApp entirely
# DISCORD_ONLY=true
```

### Step 6: Register Additional Channels

The first channel is auto-registered from `DISCORD_CHANNEL_ID` on startup. To add more channels:

```bash
sqlite3 store/messages.db "INSERT OR REPLACE INTO registered_groups (jid, name, folder, trigger_pattern, added_at, requires_trigger) VALUES ('dc:CHANNEL_ID', 'Channel Name', 'folder-name', '@AssistantName', '$(date -Iseconds)', 0)"
```

Replace:
- `CHANNEL_ID` — the Discord channel ID (right-click > Copy Channel ID)
- `Channel Name` — display name for this channel
- `folder-name` — group folder under `groups/` (e.g., `work`, `projects`)
- `AssistantName` — the bot's trigger name

Create the group folder and CLAUDE.md:
```bash
mkdir -p groups/folder-name
# Create a CLAUDE.md for the new group (see groups/main/CLAUDE.md as a template)
```

No restart needed — the message loop picks up new registrations automatically.

### Step 7: Build and Restart

```bash
npm run build
systemctl --user restart nanoclaw
```

Or for development:

```bash
npm run dev
```

## Replace WhatsApp Entirely

If user wants Discord-only:

1. Set `DISCORD_ONLY=true` in `.env`
2. The WhatsApp connection code is automatically skipped
3. All services (scheduler, IPC watcher, queue, message loop) start independently

## Features

### Multi-Channel Support

One Discord bot serves all registered channels. Each channel is a separate NanoClaw group with:
- Isolated filesystem (`groups/{folder}/`)
- Separate CLAUDE.md (memory and personality)
- Independent session state
- Own scheduled tasks

To add a channel: register it in the database and create a group folder. The bot picks it up on the next message — no restart needed.

### Chat ID Format

- **WhatsApp**: `120363336345536173@g.us` (groups) or `1234567890@s.whatsapp.net` (DM)
- **Telegram** (if added): `tg:123456789` or `tg:-1001234567890`
- **Discord**: `dc:1234567890123456789`

### Trigger Options

The bot responds when:
1. Chat has `requiresTrigger: false` in its registration
2. Bot is @mentioned in Discord (translated to TRIGGER_PATTERN automatically)
3. Message matches TRIGGER_PATTERN directly

### Discord Specifics

- 2000 character message limit (auto-split)
- Requires **Message Content Intent** enabled in Discord Developer Portal
- Multi-channel — listens on all server channels, processes only registered ones
- Ignores bot messages (`message.author.bot`)
- WebSocket-based (persistent connection, not polling)

## Troubleshooting

### Bot not responding

Check:
1. `DISCORD_BOT_TOKEN` is set in `.env`
2. Channel is registered: `sqlite3 store/messages.db "SELECT * FROM registered_groups WHERE jid LIKE 'dc:%'"`
3. **Message Content Intent** is enabled in Discord Developer Portal
4. Service is running: `systemctl --user status nanoclaw`
5. Bot has permission to see the channel in Discord

### "Used disallowed intents" error

Enable **Message Content Intent** in the Discord Developer Portal:
1. Go to https://discord.com/developers/applications
2. Select your application > **Bot**
3. Enable **Message Content Intent** under Privileged Gateway Intents

### Bot online but not seeing messages

- Check channel is registered: `sqlite3 store/messages.db "SELECT * FROM registered_groups WHERE jid LIKE 'dc:%'"`
- Check logs for "Discord message stored" entries
- Verify bot has **View Channels** permission for the channel in Discord

### Getting channel ID

1. Discord Settings > Advanced > Enable **Developer Mode**
2. Right-click the channel > **Copy Channel ID**

## Removal

To remove Discord integration:

1. Delete `src/discord.ts`
2. Remove Discord imports from `src/index.ts`
3. Remove `sendDiscordMessage` / `setDiscordTyping` routing from `sendMessage()` and `setTyping()`
4. Remove `connectDiscord()` / `stopDiscord()` calls from `main()`
5. Remove `DISCORD_ONLY` conditional in `main()`
6. Remove auto-registration block from `main()`
7. Revert `getAvailableGroups()` filter to remove `dc:` check
8. Remove `storeMessageDirect` from `src/db.ts` (only if no other channel uses it)
9. Remove Discord config from `src/config.ts`
10. Remove Discord registrations: `sqlite3 store/messages.db "DELETE FROM registered_groups WHERE jid LIKE 'dc:%'"`
11. Uninstall: `npm uninstall discord.js` (keep `dotenv` if other things use it)
12. Rebuild: `npm run build && systemctl --user restart nanoclaw`
