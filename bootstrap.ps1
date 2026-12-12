# Bootstrap a new Windows machine from nothing. From a normal (non-admin)
# PowerShell prompt:
#
#   irm https://raw.githubusercontent.com/mendsley/config/main/bootstrap.ps1 | iex
#
# Installs scoop and git, clones this repository and runs setup-win.ps1.
#
# Optional overrides, set as environment variables before running:
#   CONFIG_DIR         where to clone (default: ~\config)
#   CONFIG_BRANCH      branch to check out (default: main)
#   CONFIG_SKIP_SETUP  if set, clone only and do not run setup-win.ps1
#
# Everything lives in one function that is called on the last line, so a
# truncated download runs nothing.

function Invoke-ConfigBootstrap {
	$ErrorActionPreference = 'Stop'

	$repoUrl = 'https://github.com/mendsley/config'
	$dest = if ($env:CONFIG_DIR) { $env:CONFIG_DIR } else { Join-Path $env:USERPROFILE 'config' }
	$branch = if ($env:CONFIG_BRANCH) { $env:CONFIG_BRANCH } else { 'main' }

	[Net.ServicePointManager]::SecurityProtocol = `
		[Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

	# scoop refuses to install from an elevated shell; setup-win.ps1 elevates
	# on its own for the parts that need it.
	$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
	$principal = New-Object Security.Principal.WindowsPrincipal($identity)
	if ($principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
		throw "Run this from a normal (non-administrator) PowerShell prompt."
	}

	# A fresh machine is 'Restricted'. scoop needs RemoteSigned for the user;
	# Bypass for this process lets setup-win.ps1 run below. Leave a machine
	# that is already permissive alone. Either call can be overridden by a
	# more specific scope, which is reported as an error.
	$permissive = @('Unrestricted', 'RemoteSigned', 'Bypass')
	if ($permissive -notcontains (Get-ExecutionPolicy).ToString()) {
		try {
			Set-ExecutionPolicy -ExecutionPolicy RemoteSigned -Scope CurrentUser -Force
		} catch {
			Write-Warning "Could not set CurrentUser execution policy: $($_.Exception.Message)"
		}
	}
	if ((Get-ExecutionPolicy -Scope Process) -ne 'Bypass') {
		try {
			Set-ExecutionPolicy -ExecutionPolicy Bypass -Scope Process -Force
		} catch {
			Write-Warning "Could not set Process execution policy: $($_.Exception.Message)"
		}
	}

	# Install scoop
	if (-not (Get-Command scoop -ErrorAction SilentlyContinue)) {
		Write-Host "Installing scoop..."
		Invoke-RestMethod -Uri https://get.scoop.sh | Invoke-Expression

		if (-not (Get-Command scoop -ErrorAction SilentlyContinue)) {
			$scoopRoot = if ($env:SCOOP) { $env:SCOOP } else { Join-Path $env:USERPROFILE 'scoop' }
			$env:PATH = "$(Join-Path $scoopRoot 'shims');$env:PATH"
		}
		if (-not (Get-Command scoop -ErrorAction SilentlyContinue)) {
			throw "scoop was installed but is not on PATH."
		}
	}

	# Install git
	if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
		Write-Host "Installing git..."
		scoop install git
		if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
			throw "Failed to install git."
		}
	}

	# Clone or update the repository. HTTPS, because a new machine has no SSH
	# key yet; setup-win.ps1 switches origin to SSH when it finishes.
	if (-not (Test-Path -Path $dest)) {
		Write-Host "Cloning $repoUrl ($branch) into $dest..."
		git clone --branch $branch $repoUrl $dest
		if ($LASTEXITCODE -ne 0) {
			throw "git clone failed with exit code $LASTEXITCODE."
		}
	} elseif (Test-Path -Path (Join-Path $dest '.git')) {
		Write-Host "$dest already exists, updating..."
		git -C $dest pull --ff-only
		if ($LASTEXITCODE -ne 0) {
			Write-Warning "git pull failed; continuing with the existing checkout."
		}
	} else {
		throw "$dest exists but is not a git repository. Move it aside or set CONFIG_DIR."
	}

	if ($env:CONFIG_SKIP_SETUP) {
		Write-Host "CONFIG_SKIP_SETUP is set; not running setup-win.ps1."
		return
	}

	& (Join-Path $dest 'setup-win.ps1')
}

Invoke-ConfigBootstrap
