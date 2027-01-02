//go:build windows && amd64 && cgo

package desk

/*
#cgo LDFLAGS: -lole32 -loleaut32 -luser32
#define COBJMACROS
#include <windows.h>
#include <ole2.h>
#include <uiautomationclient.h>

static int boolProperty(IUIAutomationElement *el, PROPERTYID id) {
    VARIANT value;
    VariantInit(&value);
    HRESULT hr = IUIAutomationElement_GetCurrentPropertyValueEx(el,id,FALSE,&value);
    int result = SUCCEEDED(hr) && V_VT(&value)==VT_BOOL ? V_BOOL(&value)!=VARIANT_FALSE : -1;
    VariantClear(&value);
    return result;
}

static int stringPropertyContainsAny(IUIAutomationElement *el, PROPERTYID id, const wchar_t *const *needles, int count) {
    VARIANT value;
    VariantInit(&value);
    HRESULT hr = IUIAutomationElement_GetCurrentPropertyValueEx(el, id, FALSE, &value);
    int found = 0;
    if (SUCCEEDED(hr) && V_VT(&value) == VT_BSTR && value.bstrVal && value.bstrVal[0]) {
        for (int i = 0; i < count; i++) {
            if (wcsstr(value.bstrVal, needles[i]) != NULL) {
                found = 1;
                break;
            }
        }
    }
    VariantClear(&value);
    return found;
}

static int isEditableAriaRole(IUIAutomationElement *el) {
    static const wchar_t *const roles[] = { L"textbox", L"searchbox", L"combobox", L"spinbutton" };
    // 30101 = UIA_AriaRolePropertyId
    return stringPropertyContainsAny(el, 30101, roles, 4);
}

static int isEditableClassName(IUIAutomationElement *el) {
    static const wchar_t *const classes[] = { L"RichEdit", L"RICHEDIT", L"Scintilla", L"Chrome_OmniboxView", L"TermControl", L"Edit" };
    // 30012 = UIA_ClassNamePropertyId
    return stringPropertyContainsAny(el, 30012, classes, 6);
}

static int isNonEditorInteractive(CONTROLTYPEID kind) {
    switch (kind) {
        case UIA_ButtonControlTypeId:
        case UIA_HyperlinkControlTypeId:
        case UIA_MenuItemControlTypeId:
        case UIA_TabItemControlTypeId:
        case UIA_CheckBoxControlTypeId:
        case UIA_RadioButtonControlTypeId:
        case UIA_ScrollBarControlTypeId:
        case UIA_ToolBarControlTypeId:
        case UIA_TitleBarControlTypeId:
        case UIA_SliderControlTypeId:
        case UIA_MenuBarControlTypeId:
            return 1;
    }
    return 0;
}

static int isEditableControl(IUIAutomationElement *el, CONTROLTYPEID kind) {
    int enabled = boolProperty(el, UIA_IsEnabledPropertyId);
    if (enabled == 0) return 0;
    int hasVal = boolProperty(el, UIA_IsValuePatternAvailablePropertyId);
    int ro = (hasVal == 1) ? boolProperty(el, UIA_ValueIsReadOnlyPropertyId) : -1;
    if (ro == 1) return 0;
    if (kind == UIA_EditControlTypeId) return 1;
    if (kind == UIA_ComboBoxControlTypeId) {
        if (ro == 0 || hasVal == 1 || boolProperty(el, UIA_IsKeyboardFocusablePropertyId) == 1) return 1;
    }
    if (kind == UIA_DocumentControlTypeId) {
        // 30149 = UIA_IsTextEditPatternAvailablePropertyId
        if (ro == 0 || boolProperty(el, 30149) == 1 || isEditableAriaRole(el) || isEditableClassName(el)) return 1;
    }
    if (!isNonEditorInteractive(kind) && kind != UIA_ProgressBarControlTypeId && kind != UIA_SpinnerControlTypeId) {
        if (isEditableAriaRole(el)) return 1;
        if (boolProperty(el, 30149) == 1) return 1;
        if (hasVal == 1 && ro == 0 && (kind == UIA_CustomControlTypeId || kind == UIA_GroupControlTypeId || kind == UIA_PaneControlTypeId || kind == UIA_TextControlTypeId)) {
            return 1;
        }
    }
    return 0;
}

// Query only control metadata, never an edit control's value.
static int editorAt(double x, double y) {
    const CLSID cls = {0xff48dba4,0x60ef,0x4201,{0xaa,0x87,0x54,0x10,0x3e,0xef,0x59,0x4e}};
    const IID iid = {0x30cbe57d,0xd9d0,0x452a,{0xab,0x13,0x7a,0xc5,0xac,0x48,0x25,0xee}};
    POINT pt = {(LONG)(x*(GetSystemMetrics(SM_CXSCREEN)-1)+.5),(LONG)(y*(GetSystemMetrics(SM_CYSCREEN)-1)+.5)};
    int result = -1;
    int blockedByControl = 0;
    HRESULT hr = CoInitializeEx(NULL,COINIT_MULTITHREADED);
    int didInit = SUCCEEDED(hr);
    // Accept RPC_E_CHANGED_MODE (thread already initialized STA) instead of aborting!
    if (!didInit && hr != RPC_E_CHANGED_MODE) return result;
    IUIAutomation *uia = NULL;
    if (SUCCEEDED(CoCreateInstance(&cls,NULL,CLSCTX_INPROC_SERVER,&iid,(void**)&uia))) {
        IUIAutomationTreeWalker *walker = NULL;
        IUIAutomation_get_ControlViewWalker(uia, &walker);

        // 1. Walk hit element and up to 8 UIA ancestors (handles Electron / Antigravity / VS Code / WeChat
        //    contenteditable & rich editors where clicking text or placeholder hits an inner Text/Group/Custom node!)
        IUIAutomationElement *hit = NULL;
        if (SUCCEEDED(IUIAutomation_ElementFromPoint(uia, pt, &hit)) && hit) {
            IUIAutomationElement *cur = hit;
            for (int depth = 0; depth < 8 && cur; depth++) {
                CONTROLTYPEID kind = 0;
                if (SUCCEEDED(IUIAutomationElement_get_CurrentControlType(cur, &kind))) {
                    if (isEditableControl(cur, kind)) {
                        result = 1;
                        IUIAutomationElement_Release(cur);
                        cur = NULL;
                        break;
                    }
                    if (isNonEditorInteractive(kind)) {
                        blockedByControl = 1;
                        result = 0;
                        IUIAutomationElement_Release(cur);
                        cur = NULL;
                        break;
                    }
                }
                IUIAutomationElement *parent = NULL;
                if (walker && SUCCEEDED(IUIAutomationTreeWalker_GetParentElement(walker, cur, &parent)) && parent) {
                    IUIAutomationElement_Release(cur);
                    cur = parent;
                } else {
                    IUIAutomationElement_Release(cur);
                    cur = NULL;
                    break;
                }
            }
            if (cur) IUIAutomationElement_Release(cur);
        }

        // 2. Check focused UIA element (+ up to 4 parents) with padded bounding box (24x32px)
        //    for padded chat cards (e.g. Antigravity / ChatGPT / WeChat) where clicking padding focuses inner Edit!
        if (result != 1 && !blockedByControl) {
            IUIAutomationElement *el = NULL;
            if (SUCCEEDED(IUIAutomation_GetFocusedElement(uia, &el)) && el) {
                IUIAutomationElement *cur = el;
                for (int depth = 0; depth < 5 && cur; depth++) {
                    CONTROLTYPEID kind = 0;
                    RECT bounds;
                    if (SUCCEEDED(IUIAutomationElement_get_CurrentControlType(cur, &kind)) &&
                        isEditableControl(cur, kind) &&
                        SUCCEEDED(IUIAutomationElement_get_CurrentBoundingRectangle(cur, &bounds))) {
                        InflateRect(&bounds, 24, 32);
                        if (PtInRect(&bounds, pt)) {
                            result = 1;
                            IUIAutomationElement_Release(cur);
                            cur = NULL;
                            break;
                        }
                    }
                    IUIAutomationElement *parent = NULL;
                    if (walker && SUCCEEDED(IUIAutomationTreeWalker_GetParentElement(walker, cur, &parent)) && parent) {
                        IUIAutomationElement_Release(cur);
                        cur = parent;
                    } else {
                        IUIAutomationElement_Release(cur);
                        cur = NULL;
                        break;
                    }
                }
                if (cur) IUIAutomationElement_Release(cur);
            }
        }
        if (walker) IUIAutomationTreeWalker_Release(walker);
        IUIAutomation_Release(uia);
    }
    if (didInit) CoUninitialize();

    // 3. Win32 foreground GUI thread caret & classic Edit/RichEdit class fallback
    if (result < 0 && !blockedByControl) {
        HWND fg = GetForegroundWindow();
        DWORD fgTid = fg ? GetWindowThreadProcessId(fg, NULL) : 0;
        GUITHREADINFO info = {0};
        info.cbSize = sizeof(info);
        if (GetGUIThreadInfo(fgTid, &info)) {
            if (info.hwndCaret && (info.hwndFocus == info.hwndCaret || (info.flags & GUI_CARETBLINKING))) {
                RECT r;
                if (GetWindowRect(info.hwndCaret, &r)) {
                    InflateRect(&r, 28, 36);
                    if (PtInRect(&r, pt)) result = 1;
                }
            }
            if (result < 0 && info.hwndFocus) {
                wchar_t clsName[128] = {0};
                if (GetClassNameW(info.hwndFocus, clsName, 127) > 0 &&
                    (wcsstr(clsName, L"Edit") != NULL || wcsstr(clsName, L"RICHEDIT") != NULL ||
                     wcsstr(clsName, L"RichEdit") != NULL || wcsstr(clsName, L"Scintilla") != NULL)) {
                    RECT r;
                    if (GetWindowRect(info.hwndFocus, &r)) {
                        InflateRect(&r, 24, 32);
                        if (PtInRect(&r, pt)) result = 1;
                    }
                }
            }
        }
    }
    return result;
}
*/
import "C"

func (*Input) EditableAt(x, y float64) bool {
	// Strict editable check: NEVER fall back to ibeam cursor shape, which fires on
	// read-only web text, chat messages, and terminal output!
	return C.editorAt(C.double(x), C.double(y)) == 1
}
