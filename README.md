# fabric-dataagent-copilot-multitenant

Expose a Microsoft Fabric data agent to Microsoft 365 Copilot users in another Entra tenant, through an Azure API Management gateway or through B2B guest access. The goal is that about 100 data agents can be reached by about 100 tenants.

Published Fabric data agents (MCP servers) in **tenant A** are exposed to users of **tenants B, C, ... N** in Microsoft 365 Copilot declarative agents. There are two options:

| | [Option 1: APIM gateway](#option-1-apim-gateway) | [Option 2: B2B guests, no APIM](#option-2-b2b-guest-users-no-apim) |
|---|---|---|
| Guest users in tenant A | No | Yes, in an Entra group |
| Identity Fabric sees | The APIM managed identity | The individual user |
| Fabric permissions, RLS | Not applied per user | Applied per user, granted to a group |
| Extra Azure resources | APIM, one Entra app in tenant A, an enterprise application in each tenant | One Entra app in tenant A |
| Adding a tenant or agent | Edit a config file and rerun one script | Guests and group membership |
| Best for | Many tenants, no guest management | A known set of external users |

## Repository layout

| Path | Purpose |
|---|---|
| [infra/](infra) | Option 1: APIM with one route `/dataagent/{agent}` and a managed identity (`main.bicep`), and the policy (`policy.xml`) |
| [scripts/deploy.ps1](scripts/deploy.ps1) | Option 1: reads `config.json` (see [config.sample.json](scripts/config.sample.json)), creates the gateway app, deploys the infrastructure and gives the managed identity access to the agent workspaces |
| [ledger-data-agent/](ledger-data-agent) | Option 1: Copilot declarative agent (Agents Toolkit project), one per data agent |
| [ledger-data-agent-direct/](ledger-data-agent-direct) | Option 2: Copilot declarative agent that calls Fabric directly |
| [copilot-studio/](copilot-studio) | Option 1, optional: OpenAPI template for a Copilot Studio custom connector. `deploy.ps1` generates one `dataagent-mcp.<agent>.yaml` per agent from it (gitignored) |
| [docs/](docs) | Architecture diagrams (Mermaid source and PNG) |

## Option 1: APIM gateway

![Architecture](docs/architecture.png)

### How it works

1. A user of tenant B (or C, ... N) asks the declarative agent a question in Microsoft 365 Copilot.
2. Copilot signs the user in to **their own tenant** (authorization code + PKCE) with the multi-tenant app `dataagent-gateway`, using the `organizations` authority.
3. The user's tenant issues a token for `dataagent-gateway` itself (audience) with scope `access_as_user`.
4. Copilot calls `https://<apim-name>.azure-api.net/dataagent/<agent>` with that token.
5. APIM validates the token (any Entra tenant, audience `dataagent-gateway`, scope `access_as_user`, issuer matches the `tid` claim). It then checks the tenant (`tid`) against the list of tenants and the agents they may use, which is held in APIM. A tenant that isn't listed for this agent gets 403.
6. APIM looks up the agent's workspace and data agent in its agent list, and calls the Fabric data agent as its user-assigned managed identity, which is Contributor on that workspace. The agent queries the warehouse and the answer flows back the same way.

APIM has one route and one policy for all agents and all tenants: `POST`, `GET` and `DELETE` at `/dataagent/{agent}`. The two lists are APIM named values that `deploy.ps1` fills from `config.json`.

**Why a list when the tenant has an enterprise application?** The gateway app is multi-tenant, so the admin of any Entra tenant can create its enterprise application and consent. Nothing on your side approves that. A valid token therefore only proves who the caller is. The list is what decides which tenants may use which agents.

**Scaling:** an APIM named value holds at most 4,096 characters, so these lists suit a handful of agents and tenants. For about 100 agents and 100 tenants, move them to a data store that the policy reads (for example Azure Table Storage, read with the managed identity and cached in APIM). Then adding a tenant or agent is a row change with no redeployment. This repository does not implement that yet.

### What gets deployed in tenant A

| Item | Purpose |
|---|---|
| App registration `dataagent-gateway` (multi-tenant) | The OAuth client Copilot signs users in with, and the audience of the token APIM validates. It requests its own scope `access_as_user`, and has a client secret for the Agents Toolkit. Each consumer tenant needs an enterprise application of it. |
| User-assigned managed identity | What APIM uses to call Fabric (Contributor on each agent's workspace). It survives an APIM redeployment. |
| APIM | The route, the policy and four named values: gateway app ID, managed identity client ID, `agents` (`name=workspaceId/dataAgentId;...`) and `entitlements` (`tenantId:agent,agent;tenantId:*`). |

### Reference values

| Placeholder | Meaning |
|---|---|
| `<tenant-A-id>` | Tenant that owns the Fabric workspaces |
| `<tenant-id>` | A consumer tenant |
| `<agent>` | Short name of a data agent (lowercase letters, digits, hyphens), used in the endpoint path |
| `<workspace-id>` | Fabric workspace of that agent |
| `<data-agent-id>` | Published data agent (warehouse source) |
| `<mcp-base-url>` | `https://<apim-name>.azure-api.net/dataagent`, printed by `deploy.ps1` |
| `<gateway-app-id>` | Multi-tenant app `dataagent-gateway`, printed by `deploy.ps1` |

### Deploy (tenant A)

Copy [scripts/config.sample.json](scripts/config.sample.json) to `scripts/config.json` (gitignored). List the data agents (`name`, `workspaceId`, `dataAgentId`) and the tenants with the agents they may use (`tenantId`, `agents`, where `["*"]` means all agents). Then run:

```powershell
.\scripts\deploy.ps1 -ConfigFile .\scripts\config.json
```

The script creates the gateway app, deploys APIM, and adds the managed identity as Contributor on each agent's workspace (you need the Admin role there). It prints the agent endpoints and the steps each tenant admin must take.

To add or remove an agent or tenant, edit `config.json` and run the script again. Removing an agent also needs its workspace role removed for the managed identity in Fabric.

Also:

1. Create a client secret for the gateway app: `az ad app credential reset --id <gateway-app-id> --append`.
2. In the Fabric admin portal, **Service principals can call Fabric public APIs** must include the managed identity, for example through a security group.

### Set up a tenant

Repeat for every consumer tenant. It needs the admin of that tenant, and the tenant must be listed in `config.json` (`deploy.ps1` prints these steps).

1. Create the enterprise application:
   ```
   az login --tenant <tenant-id> --allow-no-subscriptions
   az ad sp create --id <gateway-app-id>
   ```
2. Grant admin consent (the `wrongplace` page afterwards is expected):
   ```
   https://login.microsoftonline.com/<tenant-id>/adminconsent?client_id=<gateway-app-id>&redirect_uri=https://login.microsoftonline.com/common/oauth2/nativeclient
   ```
3. Configure [ledger-data-agent/](ledger-data-agent) locally. Copy `env/.env.dev.sample` to `env/.env.dev` and fill in the app ID. Create `env/.env.dev.user` containing `MCP_SERVER_URL=<mcp-base-url>/<agent>` and `SECRET_MCP_DA_OAUTH_CLIENT_SECRET_APIMDATAAG=<client secret>`. Both files are gitignored because they hold environment-specific values. To expose another agent, use a copy of the project with another `MCP_SERVER_URL` and agent name.
4. Install the **Microsoft 365 Agents Toolkit** extension in VS Code, open [ledger-data-agent/](ledger-data-agent), sign in to Microsoft 365 with an account of that tenant and run **Lifecycle → Provision**.
5. In https://m365.cloud.microsoft/chat select **ledger-data-agentdev** and ask a question.

Users need a Microsoft 365 Copilot licence. To share the agent beyond the developer, change `AGENT_SCOPE` in `ledger-data-agent/env/.env.dev` and publish through the Microsoft 365 admin center.

### Limitations

- **Not tested:** this design has not been deployed against Azure yet. In particular these are unverified: the policy (`validate-azure-ad-token` with the `organizations` tenant, the list parsing in policy expressions), the `organizations` authority in the Agents Toolkit OAuth registration, and whether the Fabric data agent MCP endpoint accepts a managed identity token. Service principal authentication for Fabric data agents is documented as a preview.
- **Lists in APIM don't scale:** named values hold at most 4,096 characters, and every change is a redeployment of the APIM configuration. See [Scaling](#how-it-works).
- **One identity for Fabric, not per user:** Fabric sees the APIM managed identity, so Fabric per-user permissions and row-level security don't apply, and Fabric's log doesn't tell tenants apart. Per-tenant audit has to come from APIM request logging (enable diagnostics yourself, it isn't set up here).
- **APIM is the trust root:** whoever can edit the policy or the named values decides who reaches which agent, and the managed identity can reach every registered workspace. Restrict access to APIM tightly. For hard separation between groups of tenants, use a separate deployment per group.
- **Copilot side doesn't scale by itself:** each tenant provisions the declarative agent itself with the Agents Toolkit, because the OAuth registration is stored in the publishing tenant. For 100 agents in 100 tenants that is a lot of provisioning, and no automation is included.
- **Warehouse source only:** the managed identity can't run queries on semantic models (Execute Queries returns `PowerBINotAuthorizedException`), so the data agent uses the warehouse directly. Service principal authentication isn't supported for agents connected to a KQL database.
- **Secrets:** the client secret of `dataagent-gateway` is stored in `ledger-data-agent/env/.env.dev.user`, which is gitignored. Don't commit or share it.

## Option 2: B2B guest users, no APIM

Instead of a gateway, users of a partner tenant are invited as B2B guests of tenant A, and Fabric authorizes them directly.

![Architecture, guest users](docs/architecture-guest.png)

### How it works

1. A partner tenant user asks the declarative agent `ledger-data-agent-direct` a question in Microsoft 365 Copilot.
2. Copilot signs the user in to **tenant A** (authorization code + PKCE) as a B2B guest, using the single-tenant app `dataagent-direct-client` and the scope `https://api.fabric.microsoft.com/DataAgent.Execute.All`.
3. Copilot calls the Fabric MCP endpoint `https://api.fabric.microsoft.com/v1/mcp/workspaces/<workspace-id>/dataagents/<data-agent-id>/agent` with the user's token.
4. Fabric authorizes the guest through the Entra group `guest_users`, which has the **Viewer** role on the workspace. The data agent queries the warehouse as that guest.

### Reference values

| Placeholder | Meaning |
|---|---|
| `<tenant-A-id>` | Tenant that owns the Fabric workspace |
| `<workspace-id>` | Fabric workspace |
| `<data-agent-id>` | Published data agent (warehouse source) |
| `<direct-client-app-id>` | Single-tenant OAuth client app `dataagent-direct-client` in tenant A, with delegated `DataAgent.Execute.All` and admin consent |
| `guest_users` | Entra group in tenant A, members are the guest accounts |

The project is [ledger-data-agent-direct/](ledger-data-agent-direct).

### Set up

1. In tenant A, invite each partner tenant user as a guest and add the guest accounts to `guest_users`.
2. In Fabric, give `guest_users` the **Viewer** role on the workspace. Keep the workspace limited to content you want external users to read, because Viewer includes SQL read access to its warehouses.
3. Create the client secret and store it, without committing it:
   ```
   az ad app credential reset --id <direct-client-app-id>
   ```
   Put it in `ledger-data-agent-direct/env/.env.dev.user` as `SECRET_MCP_DA_OAUTH_CLIENT_SECRET_FABRICDIRECT=<secret>`, together with `TENANT_A_ID=<tenant-A-id>` and `MCP_SERVER_URL=https://api.fabric.microsoft.com/v1/mcp/workspaces/<workspace-id>/dataagents/<data-agent-id>/agent`. Also copy `env/.env.dev.sample` to `env/.env.dev` and fill in the client app ID. All of these are gitignored.
4. A partner tenant user with permission to upload custom apps opens [ledger-data-agent-direct/](ledger-data-agent-direct) in VS Code, signs in to Microsoft 365 with an account of that tenant and runs **Lifecycle → Provision**.
5. In https://m365.cloud.microsoft/chat open **ledger-data-agent-directdev**, ask "What is the total invoiced amount?" and sign in to tenant A when prompted.

### Required rights

| Where | Task | Rights needed |
|---|---|---|
| Tenant A | Create the app `dataagent-direct-client` | Application Developer or higher |
| Tenant A | Grant tenant-wide consent for `DataAgent.Execute.All` | Cloud Application Administrator, Application Administrator or Global Administrator |
| Tenant A | Invite guests | Guest Inviter or User Administrator; guest invitations must be allowed in the external collaboration settings |
| Tenant A | Create the `guest_users` group and add the guests | Groups Administrator or User Administrator |
| Tenant A | Give the group **Viewer** on the Fabric workspace | Workspace **Admin** |
| Tenant A | Fabric tenant settings | A Fabric Administrator may need to confirm that guest users can access Fabric and that Fabric data agents are enabled |
| Partner tenant | Publish the agent with the Agents Toolkit | **Upload custom apps** allowed in the Teams setup policy for the publisher (Teams Administrator or Global Administrator turns it on) |
| Partner tenant | Use the agent | A Microsoft 365 Copilot licence per user |

Not needed: admin consent in the partner tenant (the app only exists in tenant A), an Azure subscription or APIM, and elevated rights for the guests themselves. After provisioning, the publisher no longer needs the elevated role in the partner tenant, except to publish a new version.

**Why tenant-wide consent?** The app requests the delegated permission `DataAgent.Execute.All` on Fabric. Granting consent once for everyone means guests don't see a consent screen in the middle of the Copilot sign-in, and it still works when tenant A blocks user consent. It does not grant data access: the permission is delegated, so the app can only do what the signed-in user can do in Fabric, and that access comes from `guest_users` being Viewer. Without the grant, each guest would consent on first sign-in, which only works if tenant A allows user consent for guests (not tested).

### Notes and limitations

- **Per-user access:** Fabric permissions and row-level security apply to each guest. Access is managed through group membership. Remove a user from `guest_users` to revoke access.
- **Scales with users:** every external user is a guest in tenant A that has to be invited, redeem the invitation and be kept in the right group. This suits a known set of users, not hundreds of tenants.
- **Use the warehouse agent:** `da_ledger_insights` answers that its semantic model isn't accessible, even for a workspace admin, so this project uses `da_ledger_insights_wh_test`.
- **Guests must redeem the invitation** and their tenant must allow the sign-in to tenant A (cross-tenant access settings, Conditional Access).
- **Custom app upload** must be enabled in the partner tenant's Teams setup policy, otherwise Provision fails with "Custom App Upload Disabled".
- **Re-provisioning:** every publish needs a higher `version` in `appPackage/manifest.json`. After changing the OAuth registration, clear `MCP_DA_AUTH_ID_FABRICDIRECT` in `env/.env.dev` and rename the registration in `m365agents.yml`, otherwise Copilot keeps using the old stored token.
- **Native Fabric-to-Copilot publishing** still requires Fabric and Copilot in the same tenant, so the custom agent is needed here.

## Regenerate the diagrams

The Mermaid sources are [docs/architecture.mmd](docs/architecture.mmd) and [docs/architecture-guest.mmd](docs/architecture-guest.mmd).

```
npx -y @mermaid-js/mermaid-cli -i docs/architecture.mmd -o docs/architecture.png -p docs/puppeteer-config.json -s 2 -b white
npx -y @mermaid-js/mermaid-cli -i docs/architecture-guest.mmd -o docs/architecture-guest.png -p docs/puppeteer-config.json -s 2 -b white
```
