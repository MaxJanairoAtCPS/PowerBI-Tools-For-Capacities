################################################################################################################################################################################
# Script executes the load test
# If run with no parameters, it will execute the load test found in each subfolder:
#  .\Run_Load_Test_Only.ps1
# If run with parameters, it will only execute the subfolders specified:
#  .\Run_Load_Test_Only.ps1 "DemoLoadTest1" "DemoLoadTest2"
# It pauses 5 seconds between opening each window so as not to overload the client machine CPU during initiation of the load test.
# Once load test windows are opened, it waits for the user to press enter again at which point it closes *all* open Chrome windows for the current user. Note it does not just close Chrome windows it opens.
# Run this script as administrator
################################################################################################################################################################################

$htmlFileName = 'RealisticLoadTest.html'
$workingDir = $PSScriptRoot
"This script finds all subdirectories with $htmlFileName files and runs a specified number of instances of each."

$instances = [int](Read-Host -Prompt 'Enter number of instances to initiate for each report')
if ($instances -lt 1)
{
    throw 'The number of instances must be a positive integer.'
}

$numberOfPhysicalCores = ((Get-CimInstance -ClassName Win32_Processor).NumberOfCores |
    Measure-Object -Sum).Sum
if (-not $numberOfPhysicalCores -or $numberOfPhysicalCores -lt 1)
{
    throw 'Could not determine the number of physical CPU cores.'
}
"Number of chrome processes to create: $numberOfPhysicalCores (# physical cores)"
"Each chrome process requires 1-2GB RAM!"

$chromeExecutable = Get-Command chrome.exe -ErrorAction SilentlyContinue
if (-not $chromeExecutable)
{
    $chromePaths = @(
        "$env:ProgramFiles\Google\Chrome\Application\chrome.exe",
        "${env:ProgramFiles(x86)}\Google\Chrome\Application\chrome.exe",
        "$env:LOCALAPPDATA\Google\Chrome\Application\chrome.exe"
    )
    $chromeExecutable = $chromePaths | Where-Object { Test-Path $_ } | Select-Object -First 1
}
if (-not $chromeExecutable)
{
    throw 'Google Chrome was not found. Install Chrome or add chrome.exe to PATH.'
}
if ($chromeExecutable.PSObject.Properties.Name -contains 'Source')
{
    $chromeExecutable = $chromeExecutable.Source
}

$registryPath = 'HKCU:\Software\Policies\Google\Chrome'
$name = 'ChromeCleanupEnabled'
$name2 = 'ChromeCleanupReportingEnabled'
$value = 0
$originalValues = @{}
foreach ($propertyName in @($name, $name2))
{
    $property = Get-ItemProperty -Path $registryPath -Name $propertyName -ErrorAction SilentlyContinue
    if ($null -ne $property)
    {
        $originalValues[$propertyName] = $property.$propertyName
    }
    else
    {
        $originalValues[$propertyName] = $null
    }
}

try
{
    "Setting registry $registryPath to prevent Chrome's software_reporter_tool.exe from running during this test on the new profile directories"
    New-Item -Path $registryPath -Force -ErrorAction Stop | Out-Null
    foreach ($propertyName in @($name, $name2))
    {
        New-ItemProperty -Path $registryPath -Name $propertyName -Value $value -PropertyType DWORD -Force -ErrorAction Stop | Out-Null
    }

    $profile = 0
    $directories = @()
    foreach ($destinationDir in $args)
    {
        $directories += ,$destinationDir
    }
    if ($directories.Length -eq 0)
    {
        foreach ($destinationDir in Get-ChildItem -Path $workingDir -Directory)
        {
            $directories += ,$destinationDir.Name
        }
    }

    $launchedCount = 0
    foreach ($destinationDir in $directories)
    {
        $reportHtmlFile = Join-Path (Join-Path $workingDir $destinationDir) $htmlFileName
        if (Test-Path -LiteralPath $reportHtmlFile -PathType Leaf)
        {
            $loopCounter = $instances
            while ($loopCounter -gt 0)
            {
                $profileDir = Join-Path $workingDir "ChromeProfiles\Profile$profile"
                $arguments = "--user-data-dir=`"$profileDir`" --disable-default-apps --no-first-run --no-default-browser-check --new-window `"$reportHtmlFile`""
                Start-Process -FilePath $chromeExecutable -ArgumentList $arguments
                $loopCounter--
                $launchedCount++
                $profile = ($profile + 1) % $numberOfPhysicalCores
                Start-Sleep -Seconds 5
            }
        }
        else
        {
            Write-Warning "No $htmlFileName found in $destinationDir."
        }
    }

    if ($launchedCount -eq 0)
    {
        throw "No load test reports were found under $workingDir."
    }

    'Press enter when load test is complete: '
    Pause
    'closing all chrome windows'
    Start-Process -FilePath taskkill.exe -ArgumentList '/IM chrome.exe /T /F' -Wait
}
finally
{
    "Setting registry $registryPath back"
    foreach ($propertyName in @($name, $name2))
    {
        if ($null -ne $originalValues[$propertyName])
        {
            New-ItemProperty -Path $registryPath -Name $propertyName -Value $originalValues[$propertyName] -PropertyType DWORD -Force -ErrorAction SilentlyContinue | Out-Null
        }
        else
        {
            Remove-ItemProperty -Path $registryPath -Name $propertyName -ErrorAction SilentlyContinue
        }
    }
}