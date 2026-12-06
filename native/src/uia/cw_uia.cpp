// cw_uia.cpp — 苍梧 MVP 的 MSAA/UIA 桥（可选 cw_uia.dll）
// 设计约束（见 docs/cangwu-design.md §5.3）：控件语义在仓颉侧，C 侧只做
// 「快照 → UIA provider」的无状态映射；不在此层做布局/命中/状态。
// 仅提供只读树（名称/类型/边界/焦点），不提供 Invoke/Toggle 等动作模式，
// 以免出现「UIA 说能点、实际没点」的错配。
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <ole2.h>
#include <UIAutomationClient.h>
#include <UIAutomationCore.h>
#include <uiautomationcoreapi.h>
#include <vector>
#include <string>
#include <new>

#define CW_BUILD_DLL 1
extern "C" {
#include "../../include/cw/abi.h"
}

namespace {

#define CW_MSG_UIA_MSG (WM_APP + 9)
struct NodeCopy {
    int kind = 0;
    int x = 0, y = 0, w = 0, h = 0;
    int state = 0;
    std::wstring name;
    std::wstring value;   /* 输入框文本 / 滑块百分比 / 列表摘要，走 ValuePattern */
};

CRITICAL_SECTION g_lock;
bool g_lock_ready = false;
std::vector<NodeCopy> g_nodes;   // 0 未用，1..N 为子控件
HWND g_hwnd = nullptr;

double dpi_scale(HWND h) {
    typedef UINT (WINAPI* fn_dpi)(HWND);
    static fn_dpi f = (fn_dpi)GetProcAddress(GetModuleHandleW(L"user32.dll"), "GetDpiForWindow");
    if (f && h) { UINT d = f(h); if (d) return d / 96.0; }
    return 1.0;
}

long control_type(int kind) {
    switch (kind) {
        case 1: return UIA_ButtonControlTypeId;
        case 3: return UIA_EditControlTypeId;
        case 4: return UIA_CheckBoxControlTypeId;
        case 5: return UIA_SliderControlTypeId;
        case 6: return UIA_ListControlTypeId;
        case 7: return UIA_DocumentControlTypeId;
        case 8: return UIA_PaneControlTypeId;
        case 2: return UIA_GroupControlTypeId;
        default: return UIA_TextControlTypeId;
    }
}

class Provider final : public IRawElementProviderSimple,
                       public IRawElementProviderFragment,
                       public IRawElementProviderFragmentRoot,
                       public IInvokeProvider,
                       public IToggleProvider,
                       public IValueProvider {
public:
    Provider(HWND h, int idx) : hwnd_(h), idx_(idx) {}

    // ---- IUnknown ----
    ULONG STDMETHODCALLTYPE AddRef() override { return InterlockedIncrement(&ref_); }
    ULONG STDMETHODCALLTYPE Release() override {
        LONG r = InterlockedDecrement(&ref_);
        if (r == 0) delete this;
        return (ULONG)r;
    }
    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void** ppv) override {
        if (!ppv) return E_INVALIDARG;
        *ppv = nullptr;
        NodeCopy n; int k = (idx_ == 0) ? 2 : (snapshot(idx_, n) ? n.kind : 0);
        if (riid == IID_IUnknown || riid == IID_IRawElementProviderSimple)
            *ppv = static_cast<IRawElementProviderSimple*>(this);
        else if (riid == IID_IRawElementProviderFragment)
            *ppv = static_cast<IRawElementProviderFragment*>(this);
        else if (riid == IID_IRawElementProviderFragmentRoot)
            *ppv = static_cast<IRawElementProviderFragmentRoot*>(this);
        else if (riid == IID_IInvokeProvider && k == 1)
            *ppv = static_cast<IInvokeProvider*>(this);
        else if (riid == IID_IToggleProvider && k == 4)
            *ppv = static_cast<IToggleProvider*>(this);
        else if (riid == IID_IValueProvider && (k == 3 || k == 5 || k == 7 || k == 8))
            *ppv = static_cast<IValueProvider*>(this);
        else return E_NOINTERFACE;
        AddRef();
        return S_OK;
    }

    // ---- IRawElementProviderSimple ----
    HRESULT STDMETHODCALLTYPE get_ProviderOptions(ProviderOptions* p) override {
        if (!p) return E_INVALIDARG;
        *p = ProviderOptions_ServerSideProvider;
        return S_OK;
    }
    HRESULT STDMETHODCALLTYPE GetPatternProvider(PATTERNID id, IUnknown** p) override {
        if (!p) return E_INVALIDARG;
        *p = nullptr;
        NodeCopy n; int k = (idx_ == 0) ? 2 : (snapshot(idx_, n) ? n.kind : 0);
        if (id == UIA_InvokePatternId && k == 1) {
            *p = static_cast<IInvokeProvider*>(this); AddRef();
        } else if (id == UIA_TogglePatternId && k == 4) {
            *p = static_cast<IToggleProvider*>(this); AddRef();
        } else if (id == UIA_ValuePatternId && (k == 3 || k == 5 || k == 7 || k == 8)) {
            *p = static_cast<IValueProvider*>(this); AddRef();
        }
        return S_OK;
    }

    // ---- IInvokeProvider（仅按钮）----
    HRESULT STDMETHODCALLTYPE Invoke() override {
        PostMessageW(hwnd_, CW_MSG_UIA_MSG, (WPARAM)idx_, (LPARAM)0);
        return S_OK;
    }

    // ---- IToggleProvider（仅复选框）----
    HRESULT STDMETHODCALLTYPE get_ToggleState(ToggleState* p) override {
        if (!p) return E_INVALIDARG;
        NodeCopy n; bool has = snapshot(idx_, n);
        /* state 位定义与 AT-SPI 侧一致：0x1 选中/勾选、0x2 键盘焦点 */
        *p = (has && (n.state & 1)) ? ToggleState_On : ToggleState_Off;
        return S_OK;
    }
    HRESULT STDMETHODCALLTYPE Toggle() override {
        PostMessageW(hwnd_, CW_MSG_UIA_MSG, (WPARAM)idx_, (LPARAM)1);
        return S_OK;
    }
    // ---- IValueProvider（输入框/滑块/多行区/滚动容器，只读）----
    HRESULT STDMETHODCALLTYPE SetValue(LPCWSTR) override {
        return UIA_E_NOTSUPPORTED;   /* 只读：写入由用户键入触发 */
    }
    HRESULT STDMETHODCALLTYPE get_Value(BSTR* p) override {
        if (!p) return E_INVALIDARG;
        NodeCopy n;
        std::wstring v = snapshot(idx_, n) ? n.value : std::wstring();
        *p = SysAllocString(v.c_str());
        return *p ? S_OK : E_OUTOFMEMORY;
    }
    HRESULT STDMETHODCALLTYPE get_IsReadOnly(BOOL* p) override {
        if (!p) return E_INVALIDARG;
        *p = TRUE;
        return S_OK;
    }

    HRESULT STDMETHODCALLTYPE GetPropertyValue(PROPERTYID id, VARIANT* p) override {
        if (!p) return E_INVALIDARG;
        VariantInit(p);
        NodeCopy n; bool has = snapshot(idx_, n);
        switch (id) {
        case UIA_ControlTypePropertyId:
            p->vt = VT_I4; p->lVal = control_type(idx_ == 0 ? 2 : n.kind); return S_OK;
        case UIA_ValueValuePropertyId:
            if (!has) return S_OK;
            p->vt = VT_BSTR;
            p->bstrVal = SysAllocString(n.value.c_str());
            return p->bstrVal ? S_OK : E_OUTOFMEMORY;
        case UIA_NamePropertyId:
            if (idx_ == 0) { p->vt = VT_BSTR; p->bstrVal = SysAllocString(L"苍梧应用"); }
            else { p->vt = VT_BSTR; p->bstrVal = SysAllocString(n.name.c_str()); }
            return S_OK;
        case UIA_AutomationIdPropertyId:
            p->vt = VT_BSTR; p->bstrVal = SysAllocString(L"cw-control"); return S_OK;
        case UIA_IsEnabledPropertyId:
        case UIA_IsKeyboardFocusablePropertyId:
        case UIA_IsControlElementPropertyId:
        case UIA_IsContentElementPropertyId:
            p->vt = VT_BOOL; p->boolVal = VARIANT_TRUE; return S_OK;
        case UIA_HasKeyboardFocusPropertyId:
            p->vt = VT_BOOL;
            p->boolVal = (has && (n.state & 2)) ? VARIANT_TRUE : VARIANT_FALSE;
            return S_OK;
        case UIA_ProcessIdPropertyId:
            p->vt = VT_I4; p->lVal = (LONG)GetCurrentProcessId(); return S_OK;
        case UIA_FrameworkIdPropertyId:
            p->vt = VT_BSTR; p->bstrVal = SysAllocString(L"Cangwu"); return S_OK;
        default:
            break;
        }
        return S_OK;   // VT_EMPTY = 不支持
    }
    HRESULT STDMETHODCALLTYPE get_HostRawElementProvider(IRawElementProviderSimple** p) override {
        if (!p) return E_INVALIDARG;
        *p = nullptr;
        if (idx_ == 0) {
            return UiaHostProviderFromHwnd(hwnd_, p);
        }
        return S_OK;
    }

    // ---- IRawElementProviderFragment ----
    HRESULT STDMETHODCALLTYPE Navigate(NavigateDirection dir, IRawElementProviderFragment** p) override {
        if (!p) return E_INVALIDARG;
        *p = nullptr;
        if (idx_ == 0) {
            if (dir == NavigateDirection_FirstChild || dir == NavigateDirection_LastChild) {
                int n = (int)count();
                if (n > 0) *p = new (std::nothrow) Provider(hwnd_, dir == NavigateDirection_FirstChild ? 1 : n);
                if (*p) (*p)->AddRef();
            }
            return S_OK;
        }
        if (dir == NavigateDirection_Parent) {
            if (IRawElementProviderFragment* f = new (std::nothrow) Provider(hwnd_, 0))
                if (f) { *p = f; f->AddRef(); }
            return S_OK;
        }
        if (dir == NavigateDirection_NextSibling || dir == NavigateDirection_PreviousSibling) {
            int next = idx_ + (dir == NavigateDirection_NextSibling ? 1 : -1);
            if (next >= 1 && next <= (int)count()) {
                IRawElementProviderFragment* f = new (std::nothrow) Provider(hwnd_, next);
                if (f) { *p = f; f->AddRef(); }
            }
        }
        return S_OK;
    }
    HRESULT STDMETHODCALLTYPE get_BoundingRectangle(UiaRect* p) override {
        if (!p) return E_INVALIDARG;
        RECT rc{};
        if (idx_ == 0) {
            GetClientRect(hwnd_, &rc);
            POINT pt{ 0, 0 };
            ClientToScreen(hwnd_, &pt);
            rc.left = pt.x; rc.top = pt.y;
            rc.right += pt.x; rc.bottom += pt.y;
        } else {
            NodeCopy n; if (!snapshot(idx_, n)) return S_OK;
            double s = dpi_scale(hwnd_);
            POINT pt{ (LONG)(n.x * s), (LONG)(n.y * s) };
            ClientToScreen(hwnd_, &pt);
            rc.left = pt.x; rc.top = pt.y;
            rc.right = pt.x + (LONG)(n.w * s);
            rc.bottom = pt.y + (LONG)(n.h * s);
        }
        p->left = (double)rc.left; p->top = (double)rc.top;
        p->width = (double)(rc.right - rc.left);
        p->height = (double)(rc.bottom - rc.top);
        return S_OK;
    }
    HRESULT STDMETHODCALLTYPE GetRuntimeId(SAFEARRAY** p) override {
        if (!p) return E_INVALIDARG;
        SAFEARRAY* a = SafeArrayCreateVector(VT_I4, 0, 2);
        if (!a) return E_OUTOFMEMORY;
        LONG v[2] = { 0, idx_ };
        for (LONG i = 0; i < 2; i++) SafeArrayPutElement(a, &i, &v[i]);
        *p = a;
        return S_OK;
    }
    HRESULT STDMETHODCALLTYPE GetEmbeddedFragmentRoots(SAFEARRAY** p) override {
        if (p) *p = nullptr;
        return S_OK;
    }
    HRESULT STDMETHODCALLTYPE SetFocus(void) override { return S_OK; }

    HRESULT STDMETHODCALLTYPE get_FragmentRoot(IRawElementProviderFragmentRoot** p) override {
        if (!p) return E_INVALIDARG;
        *p = static_cast<IRawElementProviderFragmentRoot*>(new (std::nothrow) Provider(hwnd_, 0));
        if (*p) (*p)->AddRef();
        return S_OK;
    }

    // ---- IRawElementProviderFragmentRoot ----
    HRESULT STDMETHODCALLTYPE ElementProviderFromPoint(double x, double y, IRawElementProviderFragment** p) override {
        if (!p) return E_INVALIDARG;
        *p = nullptr;
        POINT pt{ (LONG)x, (LONG)y };
        ScreenToClient(hwnd_, &pt);
        double s = dpi_scale(hwnd_);
        POINT dip{ (LONG)(pt.x / s), (LONG)(pt.y / s) };
        size_t n = count();
        for (int i = 1; i <= (int)n; i++) {
            NodeCopy nd; if (!snapshot(i, nd)) continue;
            if (dip.x >= nd.x && dip.x < nd.x + nd.w && dip.y >= nd.y && dip.y < nd.y + nd.h) {
                *p = new (std::nothrow) Provider(hwnd_, i);
                if (*p) (*p)->AddRef();
                return S_OK;
            }
        }
        return S_OK;
    }
    HRESULT STDMETHODCALLTYPE GetFocus(IRawElementProviderFragment** p) override {
        if (!p) return E_INVALIDARG;
        *p = nullptr;
        return S_OK;
    }

private:
    static bool snapshot(int idx, NodeCopy& out) {
        if (!g_lock_ready) return false;
        bool ok = false;
        EnterCriticalSection(&g_lock);
        if (idx >= 1 && (size_t)idx <= g_nodes.size()) { out = g_nodes[idx - 1]; ok = true; }
        LeaveCriticalSection(&g_lock);
        return ok;
    }
    static size_t count() {
        if (!g_lock_ready) return 0;
        EnterCriticalSection(&g_lock);
        size_t n = g_nodes.size();
        LeaveCriticalSection(&g_lock);
        return n;
    }

    LONG ref_ = 1;
    HWND hwnd_;
    int idx_;
};

std::wstring utf8_to_wide(const char* s) {
    if (!s || !*s) return std::wstring();
    int n = MultiByteToWideChar(CP_UTF8, 0, s, -1, nullptr, 0);
    if (n <= 0) return std::wstring();
    std::wstring w((size_t)n, L'\0');
    MultiByteToWideChar(CP_UTF8, 0, s, -1, &w[0], n);
    if (!w.empty() && w.back() == L'\0') w.pop_back();
    return w;
}

} // namespace

extern "C" {

__declspec(dllexport) LRESULT __cdecl cw_uia_handle_getobject(HWND hwnd, WPARAM wparam, LPARAM lparam) {
    g_hwnd = hwnd;
    Provider* root = new (std::nothrow) Provider(hwnd, 0);
    if (!root) return 0;
    LRESULT lr = UiaReturnRawElementProvider(hwnd, wparam, lparam, root);
    root->Release();
    return lr;
}

#define CW_MSG_UIA_MSG (WM_APP + 9)
static std::vector<NodeCopy> g_build;

CW_API void CW_CALL cw_uia_publish_begin(void) {
    if (!g_lock_ready) { InitializeCriticalSection(&g_lock); g_lock_ready = true; }
    EnterCriticalSection(&g_lock);
    g_build.clear();
    LeaveCriticalSection(&g_lock);
}

CW_API void CW_CALL cw_uia_publish_node2(int32_t kind, int32_t x, int32_t y,
                                         int32_t width, int32_t height, const char* name,
                                         const char* value, int32_t state) {
    if (!g_lock_ready) return;
    NodeCopy n;
    n.kind = kind; n.x = x; n.y = y; n.w = width; n.h = height; n.state = state;
    n.name = utf8_to_wide(name);
    n.value = utf8_to_wide(value);
    EnterCriticalSection(&g_lock);
    if (g_build.size() < 256) g_build.push_back(std::move(n));
    LeaveCriticalSection(&g_lock);
}

CW_API void CW_CALL cw_uia_publish_node(int32_t kind, int32_t x, int32_t y,
                                        int32_t width, int32_t height, const char* name,
                                        int32_t state) {
    cw_uia_publish_node2(kind, x, y, width, height, name, nullptr, state);
}

CW_API void CW_CALL cw_uia_publish_end(void) {
    if (!g_lock_ready) return;
    EnterCriticalSection(&g_lock);
    g_nodes.swap(g_build);
    g_build.clear();
    LeaveCriticalSection(&g_lock);
}

__declspec(dllexport) void __cdecl cw_uia_node_center(int32_t idx, int32_t* x, int32_t* y) {
    if (x) *x = 0;
    if (y) *y = 0;
    if (!g_lock_ready) return;
    EnterCriticalSection(&g_lock);
    if (idx >= 1 && (size_t)idx <= g_nodes.size()) {
        const NodeCopy& n = g_nodes[idx - 1];
        if (x) *x = n.x + n.w / 2;
        if (y) *y = n.y + n.h / 2;
    }
    LeaveCriticalSection(&g_lock);
}

__declspec(dllexport) void __cdecl cw_uia_shutdown(void) {
    if (!g_lock_ready) return;
    EnterCriticalSection(&g_lock);
    g_nodes.clear();
    LeaveCriticalSection(&g_lock);
}

} // extern "C"









