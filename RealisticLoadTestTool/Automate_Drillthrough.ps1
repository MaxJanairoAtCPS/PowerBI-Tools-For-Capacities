param(
    [Parameter(Mandatory = $true)]
    [int[]]$Ports
)

$ErrorActionPreference = 'Stop'
$script:CommandId = 0

function Invoke-CdpMethod
{
    param(
        [System.Net.WebSockets.ClientWebSocket]$Socket,
        [string]$Method,
        [hashtable]$Parameters = @{},
        [string]$SessionId
    )

    $script:CommandId++
    $commandId = $script:CommandId
    $payload = @{
        id = $commandId
        method = $Method
        params = $Parameters
    }
    if (-not [string]::IsNullOrWhiteSpace($SessionId))
    {
        $payload.sessionId = $SessionId
    }
    $payload = $payload | ConvertTo-Json -Compress -Depth 30
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($payload)
    [void]$Socket.SendAsync(
        [System.ArraySegment[byte]]::new($bytes),
        [System.Net.WebSockets.WebSocketMessageType]::Text,
        $true,
        [System.Threading.CancellationToken]::None
    ).GetAwaiter().GetResult()

    while ($true)
    {
        $buffer = New-Object byte[] 65536
        $message = New-Object System.Text.StringBuilder
        do
        {
            $receiveResult = $Socket.ReceiveAsync(
                [System.ArraySegment[byte]]::new($buffer),
                [System.Threading.CancellationToken]::None
            ).GetAwaiter().GetResult()
            if ($receiveResult.MessageType -eq [System.Net.WebSockets.WebSocketMessageType]::Close)
            {
                throw "Chrome DevTools connection closed while waiting for $Method."
            }
            [void]$message.Append([System.Text.Encoding]::UTF8.GetString($buffer, 0, $receiveResult.Count))
        }
        while (-not $receiveResult.EndOfMessage)

        $response = $message.ToString() | ConvertFrom-Json
        if ($response.id -ne $commandId)
        {
            continue
        }
        if ($null -ne $response.error)
        {
            throw "Chrome DevTools $Method failed: $($response.error.message)"
        }
        return $response.result
    }
}

function Invoke-CdpExpression
{
    param(
        [System.Net.WebSockets.ClientWebSocket]$Socket,
        [string]$Expression,
        [string]$SessionId
    )

    $parameters = @{
        expression = $Expression
        awaitPromise = $true
        returnByValue = $true
    }
    $response = Invoke-CdpMethod -Socket $Socket -Method 'Runtime.evaluate' -Parameters $parameters -SessionId $SessionId
    if ($null -ne $response.exceptionDetails)
    {
        $details = $response.exceptionDetails
        $message = $details.exception.description
        if ([string]::IsNullOrWhiteSpace($message))
        {
            $message = $details.text
        }
        throw "Browser evaluation failed: $message"
    }
    return $response.result.value
}

function Connect-Cdp
{
    param([string]$WebSocketUrl)

    $socket = [System.Net.WebSockets.ClientWebSocket]::new()
    [void]$socket.ConnectAsync(
        [Uri]$WebSocketUrl,
        [System.Threading.CancellationToken]::None
    ).GetAwaiter().GetResult()
    [void](Invoke-CdpMethod -Socket $socket -Method 'Page.enable')
    [void](Invoke-CdpMethod -Socket $socket -Method 'Runtime.enable')
    return $socket
}

function Connect-CdpBrowser
{
    param([int]$Port)

    $version = Invoke-RestMethod -Uri "http://127.0.0.1:$Port/json/version" -TimeoutSec 3
    $socket = [System.Net.WebSockets.ClientWebSocket]::new()
    [void]$socket.ConnectAsync(
        [Uri]$version.webSocketDebuggerUrl,
        [System.Threading.CancellationToken]::None
    ).GetAwaiter().GetResult()
    return $socket
}

function Get-ReportState
{
    param([System.Net.WebSockets.ClientWebSocket]$Socket)

    $expression = @'
(async () => {
    const automation = window.drillthroughAutomation;
    if (!automation || !automation.enabled || !automation.ready || !window.report) {
        return "";
    }
    const pages = await report.getPages();
    const activePage = pages.find(page => page.isActive);
    if (!activePage) {
        return "";
    }
    const visuals = await activePage.getVisuals();
    const iframe = document.querySelector("#embedDiv iframe");
    if (!iframe) {
        return "";
    }
    const rect = iframe.getBoundingClientRect();
    return JSON.stringify({
        loadCounter: String(window.loadCounter),
        targetPages: automation.targetPages,
        drillthroughEnabled: !!automation.drillthroughEnabled,
        slicerSelections: automation.slicerSelections || [],
        activePage: { name: activePage.name, displayName: activePage.displayName },
        pages: pages.map(page => ({ name: page.name, displayName: page.displayName })),
        pageSize: activePage.defaultSize,
        iframeRect: { x: rect.x, y: rect.y, width: rect.width, height: rect.height },
        visuals: visuals.map(visual => ({
            name: visual.name,
            title: visual.title,
            type: visual.type,
            layout: visual.layout
        }))
    });
})()
'@
    $value = Invoke-CdpExpression -Socket $Socket -Expression $expression
    if ([string]::IsNullOrWhiteSpace($value))
    {
        return $null
    }
    return $value | ConvertFrom-Json
}

function Connect-PowerBiFrame
{
    param(
        [System.Net.WebSockets.ClientWebSocket]$BrowserSocket,
        [string]$ParentFrameId
    )

    $targets = Invoke-CdpMethod -Socket $BrowserSocket -Method 'Target.getTargets'
    $frameTarget = $targets.targetInfos |
        Where-Object {
            $_.type -eq 'iframe' -and
            $_.parentFrameId -eq $ParentFrameId -and
            $_.url -match '^https?://[^/]*(?:powerbi\.com|analysis\.windows\.net)/'
        } |
        Select-Object -First 1
    if ($null -eq $frameTarget)
    {
        throw 'Chrome DevTools did not expose a Power BI iframe target for this report tab.'
    }

    $attachment = Invoke-CdpMethod -Socket $BrowserSocket -Method 'Target.attachToTarget' -Parameters @{
        targetId = $frameTarget.targetId
        flatten = $true
    }
    [void](Invoke-CdpMethod -Socket $BrowserSocket -Method 'Page.enable' -SessionId $attachment.sessionId)
    [void](Invoke-CdpMethod -Socket $BrowserSocket -Method 'Runtime.enable' -SessionId $attachment.sessionId)
    return [string]$attachment.sessionId
}

function Get-MenuItems
{
    param(
        [System.Net.WebSockets.ClientWebSocket]$Socket,
        [string]$SessionId
    )

    $expression = @'
(function () {
const visibleMenus = Array.from(document.querySelectorAll('[role="menu"]'))
    .filter(menu => {
        const rect = menu.getBoundingClientRect();
        return rect.width > 0 && rect.height > 0;
    });
const menuScope = visibleMenus.length ? visibleMenus[visibleMenus.length - 1] : document;
return JSON.stringify(Array.from(menuScope.querySelectorAll('[role="menuitem"], [role="button"], button'))
    .map(element => {
        const rect = element.getBoundingClientRect();
        return {
            text: (element.innerText || element.getAttribute("aria-label") || "").trim(),
            x: rect.x,
            y: rect.y,
            width: rect.width,
            height: rect.height,
            disabled: element.disabled || element.getAttribute("aria-disabled") === "true"
        };
    })
    .filter(item => item.text && item.width > 0 && item.height > 0 && !item.disabled));
})()
'@
    $value = Invoke-CdpExpression -Socket $Socket -Expression $expression -SessionId $SessionId
    if ([string]::IsNullOrWhiteSpace($value))
    {
        return @()
    }
    $items = ConvertFrom-Json -InputObject $value
    return @($items | ForEach-Object { $_ })
}

function Move-Mouse
{
    param(
        [System.Net.WebSockets.ClientWebSocket]$Socket,
        [double]$X,
        [double]$Y
    )

    [void](Invoke-CdpMethod -Socket $Socket -Method 'Input.dispatchMouseEvent' -Parameters @{
        type = 'mouseMoved'
        x = $X
        y = $Y
    })
}

function Click-Mouse
{
    param(
        [System.Net.WebSockets.ClientWebSocket]$Socket,
        [double]$X,
        [double]$Y,
        [string]$Button = 'left',
        [int]$Modifiers = 0
    )

    [void](Invoke-CdpMethod -Socket $Socket -Method 'Input.dispatchMouseEvent' -Parameters @{
        type = 'mousePressed'
        x = $X
        y = $Y
        button = $Button
        clickCount = 1
        modifiers = $Modifiers
    })
    [void](Invoke-CdpMethod -Socket $Socket -Method 'Input.dispatchMouseEvent' -Parameters @{
        type = 'mouseReleased'
        x = $X
        y = $Y
        button = $Button
        clickCount = 1
        modifiers = $Modifiers
    })
}

function Get-MenuItemCenter
{
    param(
        [object[]]$Items,
        [string]$Text
    )

    $item = $Items |
        Where-Object { $_.text -ieq $Text -or $_.text -ilike "$Text*" } |
        Select-Object -First 1
    if ($null -eq $item)
    {
        return $null
    }
    return @{
        x = [double]$item.x + ([double]$item.width / 2)
        y = [double]$item.y + ([double]$item.height / 2)
    }
}

function Get-ActivePage
{
    param([System.Net.WebSockets.ClientWebSocket]$Socket)

    $expression = @'
(async () => {
    const pages = await report.getPages();
    const activePage = pages.find(page => page.isActive);
    return activePage ? JSON.stringify({ name: activePage.name, displayName: activePage.displayName }) : "";
})()
'@
    $value = Invoke-CdpExpression -Socket $Socket -Expression $expression
    if ([string]::IsNullOrWhiteSpace($value))
    {
        return $null
    }
    return $value | ConvertFrom-Json
}

function Get-VisualViewport
{
    param(
        [System.Net.WebSockets.ClientWebSocket]$Socket,
        [string]$SessionId,
        [object]$VisualLayout,
        [object]$PageSize
    )

    $layoutJson = ConvertTo-Json -InputObject @{
        y = [double]$VisualLayout.y
        height = [double]$VisualLayout.height
    } -Compress
    $pageWidth = [double]$PageSize.width
    $pageHeight = [double]$PageSize.height
    $expression = @"
(function () {
    const layout = $layoutJson;
    const pageWidth = $pageWidth;
    const pageHeight = $pageHeight;
    const scroller = document.querySelector('.displayAreaContainer') || document.scrollingElement || document.documentElement;
    const rect = scroller.getBoundingClientRect();
    const scaleX = scroller.clientWidth / pageWidth;
    const isScrollable = scroller.scrollHeight > scroller.clientHeight + 1;
    const scaleY = isScrollable ? scroller.scrollHeight / pageHeight : scaleX;
    const maxScrollTop = Math.max(0, scroller.scrollHeight - scroller.clientHeight);
    const visualCenterY = (layout.y + layout.height / 2) * scaleY;
    const desiredScrollTop = isScrollable
        ? Math.max(0, Math.min(maxScrollTop, visualCenterY - scroller.clientHeight / 2))
        : scroller.scrollTop;
    return JSON.stringify({
        x: rect.x,
        y: rect.y,
        clientWidth: scroller.clientWidth,
        clientHeight: scroller.clientHeight,
        scaleX: scaleX,
        scaleY: scaleY,
        scrollTop: scroller.scrollTop,
        desiredScrollTop: desiredScrollTop
    });
})()
"@
    $value = Invoke-CdpExpression -Socket $Socket -Expression $expression -SessionId $SessionId
    if ([string]::IsNullOrWhiteSpace($value))
    {
        throw 'Could not determine the embedded report viewport for the selected visual.'
    }
    return $value | ConvertFrom-Json
}

function Scroll-ReportToVisual
{
    param(
        [System.Net.WebSockets.ClientWebSocket]$PageSocket,
        [System.Net.WebSockets.ClientWebSocket]$BrowserSocket,
        [string]$SessionId,
        [object]$VisualLayout,
        [object]$PageSize,
        [object]$IframeRect
    )

    $viewport = Get-VisualViewport `
        -Socket $BrowserSocket `
        -SessionId $SessionId `
        -VisualLayout $VisualLayout `
        -PageSize $PageSize
    $scrollDelta = [double]$viewport.desiredScrollTop - [double]$viewport.scrollTop
    if ([Math]::Abs($scrollDelta) -gt 1)
    {
        $scrollX = [double]$IframeRect.x + [double]$viewport.x + ([double]$viewport.clientWidth / 2)
        $scrollY = [double]$IframeRect.y + [double]$viewport.y + ([double]$viewport.clientHeight / 2)
        [void](Invoke-CdpMethod -Socket $PageSocket -Method 'Input.dispatchMouseEvent' -Parameters @{
            type = 'mouseWheel'
            x = $scrollX
            y = $scrollY
            deltaX = 0
            deltaY = $scrollDelta
        })
        Start-Sleep -Milliseconds 250
        $viewport = Get-VisualViewport `
            -Socket $BrowserSocket `
            -SessionId $SessionId `
            -VisualLayout $VisualLayout `
            -PageSize $PageSize
    }

    return $viewport
}

function Get-SlicerCheckboxes
{
    param(
        [System.Net.WebSockets.ClientWebSocket]$PageSocket,
        [System.Net.WebSockets.ClientWebSocket]$BrowserSocket,
        [string]$SessionId,
        [object]$VisualLayout,
        [object]$PageSize,
        [object]$IframeRect
    )

    $viewport = Scroll-ReportToVisual `
        -PageSocket $PageSocket `
        -BrowserSocket $BrowserSocket `
        -SessionId $SessionId `
        -VisualLayout $VisualLayout `
        -PageSize $PageSize `
        -IframeRect $IframeRect
    $left = [double]$viewport.x + ([double]$VisualLayout.x * [double]$viewport.scaleX)
    $top = [double]$viewport.y + ([double]$VisualLayout.y * [double]$viewport.scaleY) - [double]$viewport.scrollTop
    $right = $left + ([double]$VisualLayout.width * [double]$viewport.scaleX)
    $bottom = $top + ([double]$VisualLayout.height * [double]$viewport.scaleY)
    $boundsJson = ConvertTo-Json -InputObject @{
        left = $left
        top = $top
        right = $right
        bottom = $bottom
    } -Compress
    $expression = @"
(function () {
    const bounds = $boundsJson;
    let elements = Array.from(document.querySelectorAll('input[type="checkbox"], [role="checkbox"]'));
    if (elements.length === 0) {
        elements = Array.from(document.querySelectorAll('[role="option"], [aria-checked], [aria-selected]'));
    }
    return JSON.stringify(elements.map(element => {
        const rect = element.getBoundingClientRect();
        const labelledBy = (element.getAttribute('aria-labelledby') || '')
            .split(/\s+/)
            .map(id => document.getElementById(id))
            .filter(Boolean)
            .map(label => label.innerText || label.textContent || '')
            .join(' ');
        const parentText = element.parentElement
            ? (element.parentElement.innerText || element.parentElement.textContent || '')
            : '';
        const name = (
            element.getAttribute('aria-label')
            || labelledBy
            || element.innerText
            || element.textContent
            || parentText
            || ''
        ).replace(/\s+/g, ' ').trim();
        const checked = typeof element.checked === 'boolean'
            ? element.checked
            : element.getAttribute('aria-checked') === 'true'
                || element.getAttribute('aria-selected') === 'true';
        return {
            name: name,
            x: rect.x + rect.width / 2,
            y: rect.y + rect.height / 2,
            width: rect.width,
            height: rect.height,
            checked: checked,
            insideVisual: rect.x + rect.width / 2 >= bounds.left
                && rect.x + rect.width / 2 <= bounds.right
                && rect.y + rect.height / 2 >= bounds.top
                && rect.y + rect.height / 2 <= bounds.bottom
        };
    }).filter(item => item.name
        && item.width > 0
        && item.height > 0));
})()
"@
    $value = Invoke-CdpExpression -Socket $BrowserSocket -Expression $expression -SessionId $SessionId
    if ([string]::IsNullOrWhiteSpace($value))
    {
        return @()
    }
    $checkboxes = ConvertFrom-Json -InputObject $value
    return @($checkboxes | ForEach-Object { $_ } | Sort-Object y)
}

function Set-SlicerRowSelection
{
    param(
        [System.Net.WebSockets.ClientWebSocket]$PageSocket,
        [double]$X,
        [double]$Y,
        [int]$Modifiers
    )

    [void](Invoke-CdpExpression -Socket $PageSocket -Expression 'window.drillthroughAutomation.prepareSlicerRenderWait()')
    Click-Mouse `
        -Socket $PageSocket `
        -X $X `
        -Y $Y `
        -Modifiers $Modifiers
    [void](Invoke-CdpExpression -Socket $PageSocket -Expression 'window.drillthroughAutomation.waitForSlicerRender()')
}

function Invoke-SlicerSelection
{
    param(
        [System.Net.WebSockets.ClientWebSocket]$PageSocket,
        [System.Net.WebSockets.ClientWebSocket]$BrowserSocket,
        [string]$SessionId,
        [object]$State,
        [object]$Selection
    )

    $visual = $State.visuals |
        Where-Object { $_.name -ceq [string]$Selection.visualName -and $_.type -eq 'slicer' } |
        Select-Object -First 1
    if ($null -eq $visual -or $null -eq $visual.layout)
    {
        throw "Slicer visual '$($Selection.visualName)' was not found on the active page."
    }

    $desiredValues = @($Selection.values | ForEach-Object { [string]$_ })
    if ($desiredValues.Count -eq 0)
    {
        $checkboxes = @(Get-SlicerCheckboxes `
            -PageSocket $PageSocket `
            -BrowserSocket $BrowserSocket `
            -SessionId $SessionId `
            -VisualLayout $visual.layout `
            -PageSize $State.pageSize `
            -IframeRect $State.iframeRect | Where-Object { $_.insideVisual })
        $selectedNames = @($checkboxes | Where-Object { $_.checked } | ForEach-Object { $_.name } | Select-Object -Unique)
        foreach ($selectedName in $selectedNames)
        {
            $checkboxes = @(Get-SlicerCheckboxes `
                -PageSocket $PageSocket `
                -BrowserSocket $BrowserSocket `
                -SessionId $SessionId `
                -VisualLayout $visual.layout `
                -PageSize $State.pageSize `
                -IframeRect $State.iframeRect | Where-Object { $_.insideVisual })
            $selectedRow = $checkboxes |
                Where-Object { $_.name -ceq $selectedName -and $_.checked } |
                Sort-Object y |
                Select-Object -First 1
            if ($null -ne $selectedRow)
            {
                $screenX = [double]$State.iframeRect.x + [double]$selectedRow.x
                $screenY = [double]$State.iframeRect.y + [double]$selectedRow.y
                Set-SlicerRowSelection -PageSocket $PageSocket -X $screenX -Y $screenY -Modifiers 2
            }
        }
        return
    }

    $getCheckboxes = {
        $allCheckboxes = @(Get-SlicerCheckboxes `
            -PageSocket $PageSocket `
            -BrowserSocket $BrowserSocket `
            -SessionId $SessionId `
            -VisualLayout $visual.layout `
            -PageSize $State.pageSize `
            -IframeRect $State.iframeRect)
        $visualCheckboxes = @($allCheckboxes | Where-Object { $_.insideVisual })
        if ($visualCheckboxes.Count -gt 0)
        {
            return $visualCheckboxes
        }
        return @($allCheckboxes | Where-Object { $desiredValues -ccontains $_.name })
    }
    $checkboxes = @(& $getCheckboxes)
    if ($checkboxes.Count -eq 0)
    {
        throw "No accessible checkboxes were found inside slicer '$($Selection.title)'."
    }

    foreach ($value in $desiredValues)
    {
        $matchingRows = @($checkboxes | Where-Object { $_.name -ceq $value } | Sort-Object y)
        if ($matchingRows.Count -eq 0)
        {
            throw "Value '$value' was not found as an existing checkbox in slicer '$($Selection.title)'."
        }
    }

    $selectedNames = @($checkboxes | Where-Object { $_.checked } | ForEach-Object { $_.name } | Select-Object -Unique)
    $hasUnexpectedSelection = @($selectedNames | Where-Object { $desiredValues -cnotcontains $_ }).Count -gt 0
    if ($hasUnexpectedSelection)
    {
        foreach ($selectedName in $selectedNames)
        {
            $checkboxes = @(& $getCheckboxes)
            $selectedRow = $checkboxes |
                Where-Object { $_.name -ceq $selectedName -and $_.checked } |
                Sort-Object y |
                Select-Object -First 1
            if ($null -ne $selectedRow)
            {
                $screenX = [double]$State.iframeRect.x + [double]$selectedRow.x
                $screenY = [double]$State.iframeRect.y + [double]$selectedRow.y
                Set-SlicerRowSelection -PageSocket $PageSocket -X $screenX -Y $screenY -Modifiers 2
            }
        }
        $checkboxes = @(& $getCheckboxes)
        $selectedNames = @($checkboxes | Where-Object { $_.checked } | ForEach-Object { $_.name } | Select-Object -Unique)
    }

    foreach ($value in $desiredValues)
    {
        $checkboxes = @(& $getCheckboxes)
        $row = $checkboxes |
            Where-Object { $_.name -ceq $value } |
            Sort-Object y |
            Select-Object -First 1
        if ($null -eq $row)
        {
            throw "Checkbox '$value' disappeared from slicer '$($Selection.title)' while applying the selection."
        }
        if (-not $row.checked)
        {
            $modifier = 2
            if (@($checkboxes | Where-Object { $_.checked }).Count -eq 0)
            {
                $modifier = 0
            }
            $screenX = [double]$State.iframeRect.x + [double]$row.x
            $screenY = [double]$State.iframeRect.y + [double]$row.y
            Set-SlicerRowSelection -PageSocket $PageSocket -X $screenX -Y $screenY -Modifiers $modifier
        }
    }

    $checkboxes = @(& $getCheckboxes)
    $actualSelectedNames = @($checkboxes | Where-Object { $_.checked } | ForEach-Object { $_.name } | Select-Object -Unique)
    $unexpectedNames = @($actualSelectedNames | Where-Object { $desiredValues -cnotcontains $_ })
    if ($unexpectedNames.Count -gt 0)
    {
        throw "Slicer '$($Selection.title)' has unexpected checked values: $($unexpectedNames -join ', ')."
    }
    foreach ($value in $desiredValues)
    {
        $row = $checkboxes |
            Where-Object { $_.name -ceq $value } |
            Sort-Object y |
            Select-Object -First 1
        if ($null -eq $row -or -not $row.checked)
        {
            throw "Slicer '$($Selection.title)' did not select '$value' after clicking its existing checkbox."
        }
    }
}

function Set-AutomationFailure
{
    param(
        [System.Net.WebSockets.ClientWebSocket]$Socket,
        [string]$Message
    )

    $encodedMessage = ConvertTo-Json -InputObject $Message -Compress
    [void](Invoke-CdpExpression -Socket $Socket -Expression "window.drillthroughAutomation.fail($encodedMessage)")
}

function Test-CdpDisconnect
{
    param(
        [System.Exception]$Exception,
        [System.Net.WebSockets.ClientWebSocket]$Socket,
        [System.Net.WebSockets.ClientWebSocket]$BrowserSocket
    )

    foreach ($candidate in @($Socket, $BrowserSocket))
    {
        if ($null -ne $candidate -and
            $candidate.State -ne [System.Net.WebSockets.WebSocketState]::Open)
        {
            return $true
        }
    }

    $exceptionText = if ($null -ne $Exception) { $Exception.ToString() } else { '' }
    return $exceptionText -match '(?is)(internal WebSocket error|WebSocket.*(aborted|invalid state|closed)|connection closed while waiting|session.*(detached|not found)|target.*(closed|detached|crashed)|connection.*(reset|forcibly closed))'
}

function Invoke-DrillthroughCycle
{
    param(
        [System.Net.WebSockets.ClientWebSocket]$Socket,
        [System.Net.WebSockets.ClientWebSocket]$BrowserSocket,
        [string]$ParentFrameId
    )

    $state = Get-ReportState -Socket $Socket
    if ($null -eq $state)
    {
        return $false
    }
    if ($state.pageSize.width -le 0 -or $state.pageSize.height -le 0 -or $state.iframeRect.width -le 0 -or $state.iframeRect.height -le 0)
    {
        throw 'The report page or embedded frame has no usable dimensions.'
    }

    $visuals = @($state.visuals | Where-Object {
        $null -ne $_.layout -and
        $_.layout.width -gt 60 -and
        $_.layout.height -gt 60
    })
    if ($visuals.Count -eq 0)
    {
        throw 'The active report page has no visuals that can be tested for drill-through.'
    }

    $targetLabels = New-Object System.Collections.ArrayList
    $requestedTargets = @($state.targetPages)
    if ($requestedTargets.Count -eq 0)
    {
        foreach ($page in $state.pages)
        {
            if ($page.name -ne $state.activePage.name)
            {
                [void]$targetLabels.Add([string]$page.displayName)
            }
        }
    }
    else
    {
        foreach ($targetName in $requestedTargets)
        {
            $page = $state.pages |
                Where-Object { $_.name -ieq $targetName -or $_.displayName -ieq $targetName } |
                Select-Object -First 1
            if ($null -ne $page)
            {
                [void]$targetLabels.Add([string]$page.displayName)
            }
            else
            {
                [void]$targetLabels.Add([string]$targetName)
            }
        }
    }

    $frameSessionId = Connect-PowerBiFrame -BrowserSocket $BrowserSocket -ParentFrameId $ParentFrameId
    $random = [System.Random]::new()
    $remainingVisuals = New-Object System.Collections.ArrayList
    foreach ($visual in $visuals)
    {
        [void]$remainingVisuals.Add($visual)
    }

    while ($remainingVisuals.Count -gt 0)
    {
        $visualIndex = $random.Next($remainingVisuals.Count)
        $visual = $remainingVisuals[$visualIndex]
        $remainingVisuals.RemoveAt($visualIndex)

        for ($pointAttempt = 0; $pointAttempt -lt 3; $pointAttempt++)
        {
            $viewport = Scroll-ReportToVisual `
                -PageSocket $Socket `
                -BrowserSocket $BrowserSocket `
                -SessionId $frameSessionId `
                -VisualLayout $visual.layout `
                -PageSize $state.pageSize `
                -IframeRect $state.iframeRect
            $pointX = [double]$visual.layout.x + ([double]$visual.layout.width * (0.15 + ($random.NextDouble() * 0.7)))
            $pointY = [double]$visual.layout.y + ([double]$visual.layout.height * (0.2 + ($random.NextDouble() * 0.6)))
            $screenX = [double]$state.iframeRect.x + [double]$viewport.x + ($pointX * [double]$viewport.scaleX)
            $screenY = [double]$state.iframeRect.y + [double]$viewport.y + ($pointY * [double]$viewport.scaleY) - [double]$viewport.scrollTop

            Click-Mouse -Socket $Socket -X $screenX -Y $screenY -Button 'right'
            Start-Sleep -Milliseconds 250
            $items = Get-MenuItems -Socket $BrowserSocket -SessionId $frameSessionId
            $drillthroughItem = Get-MenuItemCenter -Items $items -Text 'Drill through'
            if ($null -eq $drillthroughItem)
            {
                continue
            }

            $menuX = [double]$state.iframeRect.x + [double]$drillthroughItem.x
            $menuY = [double]$state.iframeRect.y + [double]$drillthroughItem.y
            Move-Mouse -Socket $Socket -X $menuX -Y $menuY
            Start-Sleep -Milliseconds 300
            $items = Get-MenuItems -Socket $BrowserSocket -SessionId $frameSessionId

            $availableTargets = New-Object System.Collections.ArrayList
            foreach ($targetLabel in $targetLabels)
            {
                $targetItem = Get-MenuItemCenter -Items $items -Text $targetLabel
                if ($null -ne $targetItem)
                {
                    [void]$availableTargets.Add(@{
                        label = $targetLabel
                        point = $targetItem
                    })
                }
            }
            if ($availableTargets.Count -eq 0)
            {
                $drillthroughItem = Get-MenuItemCenter -Items $items -Text 'Drill through'
                if ($null -ne $drillthroughItem)
                {
                    $menuX = [double]$state.iframeRect.x + [double]$drillthroughItem.x
                    $menuY = [double]$state.iframeRect.y + [double]$drillthroughItem.y
                    Click-Mouse -Socket $Socket -X $menuX -Y $menuY
                    Start-Sleep -Milliseconds 300
                    $items = Get-MenuItems -Socket $BrowserSocket -SessionId $frameSessionId
                    foreach ($targetLabel in $targetLabels)
                    {
                        $targetItem = Get-MenuItemCenter -Items $items -Text $targetLabel
                        if ($null -ne $targetItem)
                        {
                            [void]$availableTargets.Add(@{
                                label = $targetLabel
                                point = $targetItem
                            })
                        }
                    }
                }
            }
            if ($availableTargets.Count -eq 0)
            {
                continue
            }

            $selectedTarget = $availableTargets[$random.Next($availableTargets.Count)]
            $targetX = [double]$state.iframeRect.x + [double]$selectedTarget.point.x
            $targetY = [double]$state.iframeRect.y + [double]$selectedTarget.point.y
            Click-Mouse -Socket $Socket -X $targetX -Y $targetY

            $navigated = $false
            for ($wait = 0; $wait -lt 30; $wait++)
            {
                Start-Sleep -Milliseconds 300
                $activePage = Get-ActivePage -Socket $Socket
                if ($null -ne $activePage -and (
                    $activePage.name -ieq $selectedTarget.label -or
                    $activePage.displayName -ieq $selectedTarget.label
                ))
                {
                    $navigated = $true
                    break
                }
            }
            if (-not $navigated)
            {
                throw "Drill-through menu selection did not navigate to '$($selectedTarget.label)'."
            }

            [void](Invoke-CdpExpression -Socket $Socket -Expression 'window.drillthroughAutomation.advance()')
            return $true
        }
    }

    [void](Invoke-CdpExpression -Socket $Socket -Expression 'window.drillthroughAutomation.advance()')
    return $true
}

$handledCycles = @{}
while ($true)
{
    foreach ($port in $Ports)
    {
        try
        {
            $response = Invoke-WebRequest -UseBasicParsing -Uri "http://127.0.0.1:$port/json/list" -TimeoutSec 2
            $targets = ConvertFrom-Json -InputObject $response.Content
        }
        catch
        {
            continue
        }

        foreach ($target in $targets)
        {
            if ($target.type -ne 'page' -or $target.url -notlike '*RealisticLoadTest.html*' -or [string]::IsNullOrWhiteSpace($target.webSocketDebuggerUrl))
            {
                continue
            }

            $key = "$port/$($target.id)"
            $socket = $null
            $browserSocket = $null
            try
            {
                $socket = Connect-Cdp -WebSocketUrl $target.webSocketDebuggerUrl
                $state = Get-ReportState -Socket $socket
                if ($null -eq $state)
                {
                    continue
                }

                $cycle = [string]$state.loadCounter
                if ($handledCycles.ContainsKey($key) -and $handledCycles[$key] -eq $cycle)
                {
                    continue
                }
                $handledCycles[$key] = $cycle

                try
                {
                    $browserSocket = Connect-CdpBrowser -Port $port
                    if (@($state.slicerSelections).Count -gt 0)
                    {
                        $frameSessionId = Connect-PowerBiFrame -BrowserSocket $browserSocket -ParentFrameId $target.id
                        foreach ($selection in $state.slicerSelections)
                        {
                            Invoke-SlicerSelection `
                                -PageSocket $socket `
                                -BrowserSocket $browserSocket `
                                -SessionId $frameSessionId `
                                -State $state `
                                -Selection $selection
                        }
                    }

                    if ($state.drillthroughEnabled)
                    {
                        $completed = Invoke-DrillthroughCycle `
                            -Socket $socket `
                            -BrowserSocket $browserSocket `
                            -ParentFrameId $target.id
                    }
                    else
                    {
                        [void](Invoke-CdpExpression -Socket $socket -Expression 'window.drillthroughAutomation.advance()')
                        $completed = $true
                    }
                    if (-not $completed)
                    {
                        $handledCycles.Remove($key)
                    }
                }
                catch
                {
                    $failure = $_
                    if (Test-CdpDisconnect -Exception $failure.Exception -Socket $socket -BrowserSocket $browserSocket)
                    {
                        [void]$handledCycles.Remove($key)
                        Write-Verbose "Chrome target $($target.id) disconnected during automation; it will be retried after reload."
                    }
                    else
                    {
                        $message = $failure.Exception.Message
                        Write-Warning "Report UI automation failed for Chrome target $($target.id): $message"
                        try
                        {
                            Set-AutomationFailure -Socket $socket -Message $message
                        }
                        catch
                        {
                            if (-not (Test-CdpDisconnect -Exception $_.Exception -Socket $socket -BrowserSocket $browserSocket))
                            {
                                Write-Warning "Could not report the automation failure to Chrome target $($target.id): $($_.Exception.Message)"
                            }
                        }
                    }
                }
            }
            catch
            {
                if (Test-CdpDisconnect -Exception $_.Exception -Socket $socket -BrowserSocket $browserSocket)
                {
                    [void]$handledCycles.Remove($key)
                    Write-Verbose "Chrome target $($target.id) disconnected during inspection; it will be retried after reload."
                }
                else
                {
                    Write-Warning "Could not inspect Chrome target $($target.id): $($_.Exception.Message)"
                }
            }
            finally
            {
                if ($null -ne $socket)
                {
                    $socket.Dispose()
                }
                if ($null -ne $browserSocket)
                {
                    $browserSocket.Dispose()
                }
            }
        }
    }
    Start-Sleep -Milliseconds 500
}
