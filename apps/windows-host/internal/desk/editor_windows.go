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
    HRESULT hr = IUIAutomationElement_GetCurrentPropertyValueEx(el,id,TRUE,&value);
    int result = SUCCEEDED(hr) && V_VT(&value)==VT_BOOL ? V_BOOL(&value)!=VARIANT_FALSE : -1;
    VariantClear(&value);
    return result;
}

// Query only control metadata, never an edit control's value.
static int editorAt(double x, double y) {
    const CLSID cls = {0xff48dba4,0x60ef,0x4201,{0xaa,0x87,0x54,0x10,0x3e,0xef,0x59,0x4e}};
    const IID iid = {0x30cbe57d,0xd9d0,0x452a,{0xab,0x13,0x7a,0xc5,0xac,0x48,0x25,0xee}};
    POINT pt = {(LONG)(x*(GetSystemMetrics(SM_CXSCREEN)-1)+.5),(LONG)(y*(GetSystemMetrics(SM_CYSCREEN)-1)+.5)};
    int result = -1;
    HRESULT hr = CoInitializeEx(NULL,COINIT_MULTITHREADED);
    if (FAILED(hr)) return result;
    IUIAutomation *uia = NULL;
    if (SUCCEEDED(CoCreateInstance(&cls,NULL,CLSCTX_INPROC_SERVER,&iid,(void**)&uia))) {
        IUIAutomationElement *el = NULL;
        if (SUCCEEDED(IUIAutomation_GetFocusedElement(uia,&el)) && el) {
            RECT bounds;
            CONTROLTYPEID kind = 0;
            if (SUCCEEDED(IUIAutomationElement_get_CurrentBoundingRectangle(el,&bounds)) && PtInRect(&bounds,pt)
                && SUCCEEDED(IUIAutomationElement_get_CurrentControlType(el,&kind))) {
                int ro = boolProperty(el,UIA_ValueIsReadOnlyPropertyId);
                if (boolProperty(el,UIA_IsEnabledPropertyId)==0 || ro==1) result = 0;
                else if (kind==UIA_EditControlTypeId || (ro==0 && (kind==UIA_DocumentControlTypeId || kind==UIA_ComboBoxControlTypeId))) result = 1;
                else if (kind==UIA_ButtonControlTypeId || kind==UIA_HyperlinkControlTypeId) result = 0;
            }
            IUIAutomationElement_Release(el);
        }
        IUIAutomation_Release(uia);
    }
    CoUninitialize();
    if (result < 0) {
        GUITHREADINFO info = {0};
        info.cbSize=sizeof(info);
        if (GetGUIThreadInfo(0,&info) && info.hwndCaret && info.hwndFocus==info.hwndCaret) {
            RECT r;
            if (GetWindowRect(info.hwndCaret,&r) && PtInRect(&r,pt)) result=1;
        }
    }
    return result;
}
*/
import "C"

func (*Input) EditableAt(x, y float64) bool {
	result := C.editorAt(C.double(x), C.double(y))
	return result == 1 || result < 0 && CurrentCursorShape() == "ibeam"
}
