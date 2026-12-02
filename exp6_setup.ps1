# CSC6410 Experiment 6 - Docker network setup and verification
# Windows PowerShell 5.1; run from the EXPERIMENT 6 project directory.
# This script is safe to run again after the first successful setup.
# It NEVER removes, renames, or overwrites any existing Docker resource.
#
# Docker requires container names of at least two characters. Therefore,
# the actual names are exp6-a, exp6-b, exp6-c, and web. On exp6net,
# DNS aliases a and b let container exp6-a use "ping b", as in the task.
# When executing host commands, use "docker exec exp6-a ..." rather
# than "docker exec a ...". Container exp6-c uses the default bridge.

$ErrorActionPreference = 'Stop'

$networkName = 'exp6net'
$subnet = '10.66.6.0/24'
$outputDir = Join-Path (Get-Location).Path 'exp6_outputs'
New-Item -ItemType Directory -Force -Path $outputDir | Out-Null

function Invoke-LabDocker {
    param([Parameter(Mandatory = $true)][string[]]$DockerArgs)
    Write-Host ("`n> docker " + ($DockerArgs -join ' ')) -ForegroundColor Cyan
    & docker @DockerArgs
    if ($LASTEXITCODE -ne 0) {
        throw "Docker command failed (code $LASTEXITCODE). Keep the output for your troubleshooting record."
    }
}

function Get-LabDockerJson {
    param([Parameter(Mandatory = $true)][string[]]$DockerArgs)
    $raw = & docker @DockerArgs
    if ($LASTEXITCODE -ne 0) {
        throw "Docker inspect failed: docker $($DockerArgs -join ' ')"
    }
    return ($raw | Out-String | ConvertFrom-Json)
}

# Verify the Windows client can communicate with Docker Desktop's engine.
& docker info --format '{{.ServerVersion}}'
if ($LASTEXITCODE -ne 0) {
    throw 'Docker Desktop is not reachable. Start Docker Desktop before proceeding.'
}

$existingNetworks = @(& docker network ls --format '{{.Name}}')
if ($LASTEXITCODE -ne 0) { throw 'Unable to list networks.' }

if ($existingNetworks -contains $networkName) {
    $info = @(Get-LabDockerJson -DockerArgs @('network', 'inspect', $networkName))[0]
    $actualSubnets = @($info.IPAM.Config | ForEach-Object { $_.Subnet })
    if ($info.Driver -ne 'bridge' -or $actualSubnets -notcontains $subnet) {
        throw "'$networkName' already exists, but its driver/subnet does not match bridge/$subnet. Nothing was modified."
    }
    Write-Host "Reusing verified existing bridge $networkName ($subnet)." -ForegroundColor Yellow
} else {
    Invoke-LabDocker -DockerArgs @('network', 'create', '--driver', 'bridge', '--subnet', $subnet, $networkName)
}

# Configuration expected for each experiment container.
$specs = @(
    @{ Name = 'exp6-a'; Image = 'alpine:3.20'; Network = 'exp6net'; Alias = 'a' },
    @{ Name = 'exp6-b'; Image = 'alpine:3.20'; Network = 'exp6net'; Alias = 'b' },
    @{ Name = 'exp6-c'; Image = 'alpine:3.20'; Network = 'bridge';  Alias = '' },
    @{ Name = 'web';    Image = 'nginx:1.27-alpine'; Network = 'exp6net'; Alias = '' }
)

$existingContainers = @(& docker ps -a --format '{{.Names}}')
if ($LASTEXITCODE -ne 0) { throw 'Unable to list containers.' }

# Validate ALL existing names before creating anything. A same-named but
# unrelated container must not be modified or mistaken for the lab container.
foreach ($spec in $specs) {
    if ($existingContainers -contains $spec.Name) {
        $meta = @(Get-LabDockerJson -DockerArgs @('inspect', $spec.Name))[0]
        $actualNetworks = @($meta.NetworkSettings.Networks.PSObject.Properties.Name)
        if ($meta.Config.Image -ne $spec.Image -or $actualNetworks -notcontains $spec.Network) {
            throw "Container '$($spec.Name)' exists but does not match the expected image/network. Nothing was modified."
        }
        if (-not $meta.State.Running) {
            throw "Container '$($spec.Name)' exists but is stopped. Inspect it manually; this script will not start an unknown state."
        }
        if ($spec.Alias -ne '') {
            $attached = $meta.NetworkSettings.Networks.PSObject.Properties[$spec.Network].Value
            if (@($attached.Aliases) -notcontains $spec.Alias) {
                throw "Container '$($spec.Name)' is missing DNS alias '$($spec.Alias)'. Inspect it manually."
            }
        }
        if ($spec.Name -eq 'web') {
            $binding = @($meta.HostConfig.PortBindings.'80/tcp')
            $isLocal8080 = @($binding | Where-Object { $_.HostIp -eq '127.0.0.1' -and $_.HostPort -eq '8080' }).Count -gt 0
            if (-not $isLocal8080) {
                throw "Existing 'web' does not publish container port 80 on 127.0.0.1:8080."
            }
        }
        Write-Host "Verified existing container '$($spec.Name)': running, expected image/network." -ForegroundColor Yellow
    }
}

# Download only images needed by NEW containers.
$missingSpecs = @($specs | Where-Object { $existingContainers -notcontains $_.Name })
if ($missingSpecs.Count -gt 0) {
    $imagesNeeded = @($missingSpecs | ForEach-Object { $_.Image } | Select-Object -Unique)
    foreach ($image in $imagesNeeded) {
        & docker image inspect $image *> $null
        if ($LASTEXITCODE -ne 0) {
            Invoke-LabDocker -DockerArgs @('pull', $image)
        }
    }
}

# Create only resources that do not already exist.
$keepRunning = 'while :; do sleep 3600; done'
foreach ($spec in $missingSpecs) {
    if ($spec.Name -eq 'web') {
        Invoke-LabDocker -DockerArgs @('run', '-d', '--name', 'web', '--network', $networkName,
            '-p', '127.0.0.1:8080:80', 'nginx:1.27-alpine')
    } elseif ($spec.Network -eq $networkName) {
        Invoke-LabDocker -DockerArgs @('run', '-d', '--name', $spec.Name, '--network', $networkName,
            '--network-alias', $spec.Alias, 'alpine:3.20', 'sh', '-c', $keepRunning)
    } else {
        Invoke-LabDocker -DockerArgs @('run', '-d', '--name', $spec.Name, '--network', 'bridge',
            'alpine:3.20', 'sh', '-c', $keepRunning)
    }
}

# iproute2 supplies "ip"; bind-tools supplies DNS tests; curl checks HTTP.
# Keep existing test containers untouched when the tools are already present.
foreach ($name in @('exp6-a', 'exp6-b', 'exp6-c')) {
    & docker exec $name sh -c 'command -v ip >/dev/null && command -v nslookup >/dev/null && command -v curl >/dev/null'
    if ($LASTEXITCODE -ne 0) {
        Invoke-LabDocker -DockerArgs @('exec', $name, 'sh', '-c', 'apk add --no-cache iproute2 bind-tools curl')
    } else {
        Write-Host "Utilities already available in '$name'." -ForegroundColor DarkGreen
    }
}

# Preserve the source evidence for the report; do not overwrite experiment
# measurements or screenshots stored in this directory.
$networkJson = Join-Path $outputDir 'phase3_network_inspect.json'
$containerJson = Join-Path $outputDir 'phase3_container_inspect.json'
& docker network inspect $networkName | Out-File -FilePath $networkJson -Encoding utf8
if ($LASTEXITCODE -ne 0) { throw 'Failed to record network inspection.' }
& docker inspect exp6-a exp6-b exp6-c web | Out-File -FilePath $containerJson -Encoding utf8
if ($LASTEXITCODE -ne 0) { throw 'Failed to record container inspection.' }

Write-Host "`nSetup verified: exp6-a (alias a), exp6-b (alias b), exp6-c (default bridge), web." -ForegroundColor Green
Invoke-LabDocker -DockerArgs @('ps', '--format', 'table {{.Names}}\t{{.Image}}\t{{.Networks}}\t{{.Ports}}')
Invoke-LabDocker -DockerArgs @('port', 'web')
Write-Host "`nEvidence saved in: $outputDir" -ForegroundColor Green
Write-Host 'Next: inspect exp6-a, exp6-b, and exp6-c using docker exec; leave the containers running.' -ForegroundColor Green
