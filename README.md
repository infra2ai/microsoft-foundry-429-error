# Azure OpenAI 429 errors: the lab

The lab of the Infra2AI video **Azure OpenAI 429 Errors: Quota, Deployment Types and How to Fix Them**.

It deploys a Microsoft Foundry resource with one small chat deployment and almost no capacity (1 unit = 1,000 tokens a minute), so a short burst of requests is answered with `429 Too Many Requests`.
Then you read the error, raise the limit, send a spike, retry it, and test what `max_completion_tokens` does to your limit.

| File | What |
|---|---|
| `deploy.ps1` | Deploys everything: the resource group, a Foundry resource (Microsoft Entra sign-in only, no keys), a project, the deployment, and the Foundry User role for you |
| `cleanup.ps1` | Deletes the resource group, then purges the deleted Foundry resource (Azure keeps it 48 hours otherwise) |
| `bicep/main.bicep` | The resources. Change `capacity`, deploy again, and the limit changes |

One script for Windows and macOS: `deploy.ps1` and `cleanup.ps1` run in Windows PowerShell 5.1 and in PowerShell 7 (`pwsh`) on Windows, macOS and Linux.

## What you need

* An Azure subscription, and the Owner role on it (or Contributor and User Access Administrator on the resource group): the deployment gives you a role on the Foundry resource.
* [Azure CLI](https://aka.ms/installazurecli) 2.61 or later, signed in with `az login`.
* Quota for the model in the region. The script checks it first (`az cognitiveservices usage list --location eastus2`). The default is `gpt-5.4-mini` in `eastus2`; pick another model or region with `-Model` and `-Location`.
* `bash`, `zsh` or Git Bash with `curl`, for the experiments below.

Cost: you pay for tokens only, and the lab sends a few thousand. Nothing here reserves capacity (no provisioned throughput).

## Deploy

```powershell
./deploy.ps1
```

It takes a few minutes. At the end it prints the endpoint and the commands to try. Useful parameters: `-Location`, `-Model`, `-ModelVersion`, `-DeploymentName`, `-Capacity`, `-SubscriptionId`, `-AccountName`.

## Experiments

Replace `<account>` with the name of your Foundry resource (the script prints it).

```bash
# 1. A token for Azure AI services, as you (no keys: the resource accepts Microsoft Entra sign-in only)
TOKEN=$(az account get-access-token --resource https://cognitiveservices.azure.com --query accessToken -o tsv)
URL=https://<account>.openai.azure.com/openai/v1/chat/completions
BODY='{"model":"chat-small","messages":[{"role":"user","content":"Say hello in five words."}],"max_completion_tokens":50}'
ask() { curl -s "$URL" -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" -d "$BODY" "$@"; }

# 2. One request: the status, and the limits of the deployment
ask -si | grep -iE '^(HTTP|x-ratelimit-limit)'

# 3. Ten requests at once: a few succeed, the others are rejected with 429
for i in $(seq 10); do ask -o /dev/null -w "%{http_code}\n" & done | sort | uniq -c

# 4. A rejected request in full: the status, Retry-After, and the message that names the limit
ask -si | grep -iE '^(HTTP|retry-after)|"(message|code)"'
```

Wait a minute between the experiments: at this size the limiter refills slowly.

## Raise the limit

In the Foundry portal: **Models**, the actions menu of the deployment, **Edit**, **Tokens per Minute Rate Limit**, **Save**. Or deploy again:

```powershell
./deploy.ps1 -Capacity 60
```

The deployment updates in seconds, but the new limit takes a minute or two to reach the service (lowering it can take longer). Check what the service reports now with `ask -si | grep -iE '^(HTTP|x-ratelimit-limit)'`. At 60 units this model allows 60 requests and 60,000 tokens a minute.

```bash
# 5. A spike of 100 requests at once: about sixty get through, the rest are rejected
for i in $(seq 100); do ask -o /dev/null -w "%{http_code}\n" & done | sort | uniq -c

# 6. The same spike, but every request retries when it gets a 429 (curl waits as long as Retry-After says)
for i in $(seq 100); do ask --fail --retry 8 -o /dev/null -w "%{http_code}\n" & done | sort | uniq -c

# 7. Does max tokens count against your limit? Ask for 100,000 output tokens on a deployment limited to 60,000 tokens a minute
BODY='{"model":"chat-small","messages":[{"role":"user","content":"Say hello in five words."}],"max_completion_tokens":100000}' ask -si | grep -iE '^(HTTP|x-ratelimit-(limit|remaining)-tokens)'
```

In the video's run, experiment 5 gave about 64 successes and 36 rejections, experiment 6 ended with all 100 succeeding after about 40 seconds, and experiment 7 was accepted: only the tokens of the prompt came off the remaining tokens.
Your numbers will differ a little. They also depend on the model: the ratio of requests to tokens is set per model.

## Clean up

```powershell
./cleanup.ps1
```

## Notes

* The resource has `disableLocalAuth` on: there are no API keys, only Microsoft Entra sign-in. Your user gets the **Foundry User** role on the resource, which includes the data actions to call the models.
* A deleted Foundry resource is soft-deleted for 48 hours and keeps its name and its quota. `cleanup.ps1` purges it; `deploy.ps1` purges a stale one of its own resource group if it finds it.
* Provisioned throughput, spillover, and API Management as an AI gateway are covered in the video but not deployed here: provisioned capacity is billed by the hour.
