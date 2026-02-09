---
name: add-network-isolation
description: Add Docker network isolation to block LAN access for non-main groups. Use when deploying NanoClaw on a network with sensitive LAN resources (NAS, internal services, home automation, etc.). Main group keeps full access; other groups are internet-only by default with per-group override option.
---

# Add Network Isolation

This skill configures Docker network isolation to prevent non-main group containers from accessing your local network (LAN). Containers can still reach the internet for web search, fetching URLs, etc.

## Security Model

| Group Type | Network | LAN Access | Internet |
|------------|---------|------------|----------|
| Main | `nanoclaw-full` | Yes | Yes |
| Non-main (default) | `nanoclaw-restricted` | **No** | Yes |
| Non-main + `allowLanAccess: true` | `nanoclaw-full` | Yes | Yes |

**What gets blocked for non-main groups:**
- RFC 1918 private ranges: `10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`
- This includes your router, NAS, printers, home automation, internal APIs, etc.

## Prerequisites

- Docker installed and running
- Linux host (iptables-based isolation)
- sudo access for one-time network setup

## Implementation

### Step 1: Update Types

Read `src/types.ts` and add `allowLanAccess` to the `ContainerConfig` interface:

```typescript
export interface ContainerConfig {
  additionalMounts?: AdditionalMount[];
  timeout?: number;
  allowLanAccess?: boolean; // Grant LAN access to non-main group (default: false)
}
```

### Step 2: Create Network Setup Module

Create a new file `src/network-setup.ts`:

```typescript
/**
 * Docker Network Setup for NanoClaw
 * Verifies isolated networks exist for container security
 */
import { execSync } from 'child_process';
import { logger } from './logger.js';

export const NETWORK_FULL = 'nanoclaw-full';
export const NETWORK_RESTRICTED = 'nanoclaw-restricted';

/**
 * Check if a Docker network exists
 */
function networkExists(name: string): boolean {
  try {
    execSync(`docker network inspect ${name}`, { stdio: 'pipe' });
    return true;
  } catch {
    return false;
  }
}

/**
 * Verify Docker networks are configured.
 * Networks and iptables rules are set up once via setup-networks.sh
 */
export function ensureDockerNetworks(): void {
  const fullExists = networkExists(NETWORK_FULL);
  const restrictedExists = networkExists(NETWORK_RESTRICTED);

  if (!fullExists || !restrictedExists) {
    const missing = [];
    if (!fullExists) missing.push(NETWORK_FULL);
    if (!restrictedExists) missing.push(NETWORK_RESTRICTED);

    logger.error(
      { missing },
      'Docker networks not configured. Run the setup script: .claude/skills/add-network-isolation/setup-networks.sh'
    );
    throw new Error(
      `Docker networks not configured: ${missing.join(', ')}. ` +
      'Run: bash .claude/skills/add-network-isolation/setup-networks.sh'
    );
  }

  logger.info('Docker networks verified');
}
```

### Step 3: Update Container Runner

Read `src/container-runner.ts` and make the following changes:

**Add import at the top:**

```typescript
import { NETWORK_FULL, NETWORK_RESTRICTED } from './network-setup.js';
```

**Add network selection function** (place near other helper functions, around line 55):

```typescript
/**
 * Select Docker network based on group privileges.
 * - Main group: full network access (LAN + internet)
 * - Non-main groups: restricted by default (internet only)
 * - Non-main with allowLanAccess: full network access
 */
function selectContainerNetwork(group: RegisteredGroup, isMain: boolean): string {
  // Main group always gets full access
  if (isMain) {
    return NETWORK_FULL;
  }

  // Check per-group override
  if (group.containerConfig?.allowLanAccess === true) {
    return NETWORK_FULL;
  }

  // Default: restricted network for non-main groups
  return NETWORK_RESTRICTED;
}
```

**Update `buildContainerArgs` function** to accept and use network parameter:

Find the function (around line 208) and update it:

```typescript
function buildContainerArgs(
  mounts: VolumeMount[],
  containerName: string,
  networkName: string
): string[] {
  const args: string[] = ['run', '-i', '--rm', '--name', containerName];

  // Add network flag
  args.push('--network', networkName);

  // Docker: -v with :ro suffix for readonly
  for (const mount of mounts) {
    if (mount.readonly) {
      args.push('-v', `${mount.hostPath}:${mount.containerPath}:ro`);
    } else {
      args.push('-v', `${mount.hostPath}:${mount.containerPath}`);
    }
  }

  args.push(CONTAINER_IMAGE);

  return args;
}
```

**Update the call to `buildContainerArgs`** in `runContainerAgent` (around line 242):

```typescript
const networkName = selectContainerNetwork(group, input.isMain);
const containerArgs = buildContainerArgs(mounts, containerName, networkName);
```

**Update the debug logging** to include network info (around line 244):

```typescript
logger.debug(
  {
    group: group.name,
    containerName,
    network: networkName,
    mounts: mounts.map(
      (m) =>
        `${m.hostPath} -> ${m.containerPath}${m.readonly ? ' (ro)' : ''}`,
    ),
    containerArgs: containerArgs.join(' '),
  },
  'Container configuration',
);
```

### Step 4: Update Startup

Read `src/index.ts` and add network verification to startup:

**Add import at the top:**

```typescript
import { ensureDockerNetworks } from './network-setup.js';
```

**Add call in `main()` function** before `initDatabase()`:

```typescript
async function main(): Promise<void> {
  ensureDockerNetworks();  // Verify Docker networks are configured
  initDatabase();
  logger.info('Database initialized');
  // ... rest of main()
}
```

**Note:** If there's an existing `ensureContainerSystemRunning()` call for Apple Container, you can remove it since this skill is Docker-only.

### Step 5: Set Up Docker Networks (User Action Required)

Tell the user:

> Now I need you to run the network setup script. This creates the Docker networks and configures iptables rules to block LAN access for restricted containers.
>
> The script requires sudo for iptables configuration. Run:
>
> ```bash
> bash .claude/skills/add-network-isolation/setup-networks.sh
> ```
>
> This only needs to be done once - the rules persist across reboots via iptables-persistent.

Wait for user to confirm they've run the script.

### Step 6: Rebuild and Restart

```bash
npm run build
```

If running as a service, restart it. Otherwise start with:

```bash
npm start
```

## Testing

### Verify Networks Exist

```bash
docker network ls | grep nanoclaw
```

Expected output:
```
xxxxxxxxxxxx   nanoclaw-full         bridge    local
xxxxxxxxxxxx   nanoclaw-restricted   bridge    local
```

### Verify iptables Rules

```bash
sudo iptables -L DOCKER-USER -n | grep -E "10\.0\.0\.0|172\.16\.0\.0|192\.168\.0\.0"
```

Expected: Three DROP rules for the restricted subnet.

### Test Isolation

Test that restricted network blocks LAN (replace IP with a LAN device):

```bash
docker run --rm --network nanoclaw-restricted alpine ping -c1 -W2 192.168.1.1
```

Expected: Request timeout or "Network unreachable"

Test that restricted network allows internet:

```bash
docker run --rm --network nanoclaw-restricted alpine ping -c1 8.8.8.8
```

Expected: Success

Test that full network allows LAN:

```bash
docker run --rm --network nanoclaw-full alpine ping -c1 192.168.1.1
```

Expected: Success

### Integration Test

1. Send a message to a non-main group
2. Have the agent try to access a LAN IP (e.g., `curl http://192.168.1.100`)
3. Should fail with connection timeout

## Per-Group LAN Access

To grant a specific non-main group LAN access, update its configuration in the database.

From the main channel, tell the agent:

> Update the IoT Team group to allow LAN access

The agent should update the group's `containerConfig` to include `allowLanAccess: true`.

Alternatively, directly in SQLite:

```sql
UPDATE registered_groups
SET container_config = json_set(
  COALESCE(container_config, '{}'),
  '$.allowLanAccess',
  true
)
WHERE folder = 'iot-team';
```

## Troubleshooting

### "Docker networks not configured" error

The networks weren't created. Run the setup script:

```bash
bash .claude/skills/add-network-isolation/setup-networks.sh
```

### Containers still reach LAN

Check iptables rules are in place:

```bash
sudo iptables -L DOCKER-USER -n -v
```

If rules are missing, re-run the setup script.

### iptables rules lost after reboot

Ensure iptables-persistent is installed and rules are saved:

```bash
sudo apt install -y iptables-persistent
sudo netfilter-persistent save
```

### Container fails to start with network error

Verify the network exists:

```bash
docker network inspect nanoclaw-restricted
```

If it doesn't exist, re-run the setup script.

### DNS not working in restricted containers

The setup script doesn't explicitly allow DNS. If containers can't resolve hostnames, add DNS allow rules:

```bash
SUBNET=$(docker network inspect nanoclaw-restricted --format '{{range .IPAM.Config}}{{.Subnet}}{{end}}')
sudo iptables -I DOCKER-USER -s $SUBNET -d 8.8.8.8 -p udp --dport 53 -j ACCEPT
sudo iptables -I DOCKER-USER -s $SUBNET -d 1.1.1.1 -p udp --dport 53 -j ACCEPT
sudo netfilter-persistent save
```

## Removal

To remove network isolation:

1. Remove the `ensureDockerNetworks()` call from `src/index.ts`
2. Remove the network parameter from `buildContainerArgs()` and its call site
3. Remove `selectContainerNetwork()` function
4. Delete `src/network-setup.ts`
5. Remove `allowLanAccess` from `src/types.ts` ContainerConfig
6. Rebuild: `npm run build`

Optionally clean up Docker networks:

```bash
docker network rm nanoclaw-full nanoclaw-restricted
```

Remove iptables rules:

```bash
SUBNET=$(docker network inspect nanoclaw-restricted --format '{{range .IPAM.Config}}{{.Subnet}}{{end}}' 2>/dev/null)
if [ -n "$SUBNET" ]; then
  sudo iptables -D DOCKER-USER -s $SUBNET -d 10.0.0.0/8 -j DROP
  sudo iptables -D DOCKER-USER -s $SUBNET -d 172.16.0.0/12 -j DROP
  sudo iptables -D DOCKER-USER -s $SUBNET -d 192.168.0.0/16 -j DROP
  sudo netfilter-persistent save
fi
```
