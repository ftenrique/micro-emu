$ErrorActionPreference = "Stop"

trap {
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 1
}

if ($null -eq $WindowHandle) {
    throw "$AgentName window handle was not supplied"
}

Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes

$descendants = [System.Windows.Automation.TreeScope]::Descendants
$allElements = [System.Windows.Automation.Condition]::TrueCondition
$isT3 = $AgentName -eq 'T3 Code'

if ($isT3) {
    # Electron exposes the composer only after accessibility is activated.
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public class T3ComposerWindow {
    [DllImport("user32.dll")]
    public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    public static extern IntPtr FindWindowExW(IntPtr parent, IntPtr child, string className, string title);
    [DllImport("oleacc.dll")]
    public static extern int AccessibleObjectFromWindow(IntPtr hwnd, uint id, ref Guid iid, [MarshalAs(UnmanagedType.IUnknown)] out object result);
}
"@
    if ($T3ComposerAction -ne 'finish-voice' -and [T3ComposerWindow]::GetForegroundWindow() -ne [IntPtr]$WindowHandle) {
        throw 'The T3 Code window is no longer focused'
    }
    $renderWindow = [T3ComposerWindow]::FindWindowExW(
        [IntPtr]$WindowHandle, [IntPtr]::Zero, 'Chrome_RenderWidgetHostHWND', $null)
    if ($renderWindow -eq [IntPtr]::Zero) { $renderWindow = [IntPtr]$WindowHandle }
    $iid = [Guid]'618736e0-3c3d-11cf-810c-00aa00389b71'
    $accessible = $null
    $null = [T3ComposerWindow]::AccessibleObjectFromWindow(
        $renderWindow, [uint32]4294967280, [ref]$iid, [ref]$accessible)
    if ($null -ne $accessible) {
        $null = [System.Runtime.InteropServices.Marshal]::ReleaseComObject($accessible)
    }
}

function Find-ComposerCandidates {
    param([System.Windows.Automation.AutomationElement]$Root)

    $candidates = @()
    $elements = $Root.FindAll($descendants, $allElements)
    for ($index = 0; $index -lt $elements.Count; $index++) {
        $element = $elements.Item($index)
        try {
            $current = $element.Current
            if (-not $current.IsEnabled -or -not $current.IsKeyboardFocusable) { continue }

            $name = if ($null -eq $current.Name) { "" } else { $current.Name }
            $controlType = $current.ControlType
            $isTextInput = $controlType -eq [System.Windows.Automation.ControlType]::Edit -or
                $controlType -eq [System.Windows.Automation.ControlType]::Document
            if (-not $isTextInput) { continue }
            if ($isT3 -and ($current.IsOffscreen -or $current.ClassName -notmatch '(^|\s)composer-tiptap(\s|$)')) {
                continue
            }

            # Search fields, sidebar filters, terminals, and preview URL bars
            # are also Edit controls. They must never win over the message composer.
            if ($name -match "(?i)search|filter|session|project|find|terminal|url|address") { continue }

            $rect = $current.BoundingRectangle
            if ($rect.Width -le 0 -or $rect.Height -le 0) { continue }

            $score = if ($controlType -eq [System.Windows.Automation.ControlType]::Edit) { 100 } else { 80 }
            if ($name -match "(?i)message|prompt|composer|chat|ask|reply|question") { $score += 40 }
            # When Chromium exposes only anonymous text controls, the composer
            # is normally the lowest usable input in the agent window.
            $score += [Math]::Min(30, [int]($rect.Bottom / 100))
            if ($isT3 -and $current.HasKeyboardFocus) { $score += 1000 }
            $candidates += [PSCustomObject]@{ Element = $element; Score = $score; Bottom = $rect.Bottom }
        }
        catch {
            # UIA elements can disappear while React/Chromium is rendering.
            continue
        }
    }
    return $candidates | Sort-Object Score, Bottom -Descending
}

function Find-T3Buttons {
    param(
        [System.Windows.Automation.AutomationElement]$Container,
        [string]$NamePattern
    )

    $buttonCondition = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Button)
    $Container.FindAll($descendants, $buttonCondition) | Where-Object {
        ($T3ComposerAction -eq 'finish-voice' -or -not $_.Current.IsOffscreen) -and
            $_.Current.Name -match $NamePattern
    }
}

function Find-T3ComposerButton {
    param(
        [System.Windows.Automation.AutomationElement]$Composer,
        [string]$NamePattern
    )

    # Stop before reaching another composer's controls in a split view.
    $walker = [System.Windows.Automation.TreeWalker]::RawViewWalker
    $editCondition = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Edit)
    $container = $walker.GetParent($Composer)
    while ($null -ne $container -and $container.Current.ControlType -ne [System.Windows.Automation.ControlType]::Document) {
        $edits = $container.FindAll($descendants, $editCondition)
        foreach ($edit in $edits) {
            if ($edit.Current.ClassName -match '(^|\s)composer-tiptap(\s|$)' -and -not (Test-SameElement $edit $Composer)) {
                return
            }
        }
        $buttons = @(Find-T3Buttons $container $NamePattern)
        if ($buttons.Count -gt 0) {
            if ($buttons.Count -eq 1 -and $buttons[0].Current.IsEnabled) { return $buttons[0] }
            return
        }
        $container = $walker.GetParent($container)
    }
}

function Invoke-T3Button {
    param([System.Windows.Automation.AutomationElement]$Button)

    if ($T3ComposerAction -ne 'finish-voice' -and [T3ComposerWindow]::GetForegroundWindow() -ne [IntPtr]$WindowHandle) {
        throw 'The T3 Code window lost focus before activating its composer control'
    }
    $invoke = $Button.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern)
    $invoke.Invoke()
}

function Test-SameElement {
    param(
        [System.Windows.Automation.AutomationElement]$First,
        [System.Windows.Automation.AutomationElement]$Second
    )

    try {
        $firstId = $First.GetRuntimeId()
        $secondId = $Second.GetRuntimeId()
        if ($firstId.Count -ne $secondId.Count) { return $false }
        for ($index = 0; $index -lt $firstId.Count; $index++) {
            if ($firstId[$index] -ne $secondId[$index]) { return $false }
        }
        return $true
    }
    catch {
        return $false
    }
}

$root = [System.Windows.Automation.AutomationElement]::FromHandle([IntPtr]$WindowHandle)
if ($null -eq $root) {
    throw "$AgentName window is not available to Windows UI Automation"
}

$timer = [System.Diagnostics.Stopwatch]::StartNew()
if ($isT3 -and $T3ComposerAction -eq 'finish-voice') {
    # T3 disables Finish while initializing the recorder. A quick release
    # must wait until it can finish the recording it just started.
    do {
        $finish = @(Find-T3Buttons $root '^Finish voice input$')
        if ($finish.Count -eq 1 -and $finish[0].Current.IsEnabled) {
            Invoke-T3Button $finish[0]
            [Console]::Out.WriteLine('voice-finished')
            exit 0
        }
        Start-Sleep -Milliseconds 100
    } while ($timer.ElapsedMilliseconds -lt 5000)

    # Cancel a recording that is still preparing after the knob was released.
    $finish = @(Find-T3Buttons $root '^Finish voice input$')
    $cancel = @(Find-T3Buttons $root '^Cancel voice input$')
    if ($finish.Count -eq 1 -and -not $finish[0].Current.IsEnabled -and
        $cancel.Count -eq 1 -and $cancel[0].Current.IsEnabled) {
        Invoke-T3Button $cancel[0]
        throw 'T3 voice input was still preparing when the knob was released'
    }
    throw 'T3 did not expose an active voice recording to finish'
}

while ($timer.ElapsedMilliseconds -lt 2500) {
    $candidates = @(Find-ComposerCandidates $root)
    if ($isT3 -and $candidates.Count -gt 0) {
        $namePattern = if ($T3ComposerAction -eq 'start-voice') {
            '^Start voice input$'
        } else {
            '^(Submit message|Send message|Queue message|Steer message|Update queued message|Compact and send)$'
        }
        $button = Find-T3ComposerButton $candidates[0].Element $namePattern
        if ($null -ne $button) {
            Invoke-T3Button $button
            $result = if ($T3ComposerAction -eq 'start-voice') { 'voice-started' } else { 'submitted' }
            [Console]::Out.WriteLine($result)
            exit 0
        }
        if ($T3ComposerAction -eq 'submit') {
            [Console]::Out.WriteLine('no-submit')
            exit 0
        }
        Start-Sleep -Milliseconds 100
        continue
    }
    foreach ($candidate in $candidates) {
        try {
            $candidate.Element.SetFocus()
            Start-Sleep -Milliseconds 60
            $focused = [System.Windows.Automation.AutomationElement]::FocusedElement
            if ($null -ne $focused -and (Test-SameElement $focused $candidate.Element)) {
                [Console]::Out.WriteLine("focused")
                exit 0
            }
        }
        catch {
            continue
        }
    }
    Start-Sleep -Milliseconds 150
}

if ($isT3) {
    throw "Could not find an enabled T3 composer control for $T3ComposerAction"
}
throw "Could not focus the $AgentName message composer"
