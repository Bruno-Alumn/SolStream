// window_accessible.cpp -- see window_accessible.h.

#include "window_accessible.h"

// LiveSetting_Property_GUID and CLSID_AccPropServices are declared by these
// headers and defined by no import library MSVC ships, as host_window.cpp says.
#include <initguid.h>
#include <oleacc.h>
#include <uiautomation.h>

#include <memory>
#include <mutex>

#include "media/log.h"

namespace solstream {
namespace {

/// What the object answers from. Never changed once it is published.
struct View {
    HWND window = nullptr;
    HWND token_edit = nullptr;
    UINT ask_message = 0;
    AccessScreen screen;
};
using ViewPtr = std::shared_ptr<const View>;

/// Behind the object, and like it never freed: a client's thread inside this
/// process may still be asking while the process ends.
struct Published {
    std::mutex mutex;
    ViewPtr view;  ///< null before the window is there and once it has gone
};

Published& State() {
    static Published& state = *new Published;
    return state;
}

ViewPtr Current() {
    std::lock_guard<std::mutex> lock(State().mutex);
    return State().view;
}

ViewPtr Swap(ViewPtr next) {
    std::lock_guard<std::mutex> lock(State().mutex);
    State().view.swap(next);
    return next;
}

bool HasKeyboard(HWND window) {
    GUITHREADINFO info{};
    info.cbSize = sizeof(info);
    return GetGUIThreadInfo(GetWindowThreadProcessId(window, nullptr), &info)
        && info.hwndFocus == window;
}

HRESULT GiveText(const wchar_t* text, BSTR* out) {
    if (text == nullptr || *text == 0) {
        return S_FALSE;
    }
    *out = SysAllocString(text);
    return *out != nullptr ? S_OK : E_OUTOFMEMORY;
}

void GiveChild(long id, VARIANT* out) {
    out->vt = VT_I4;
    out->lVal = id;
}

const wchar_t* ActionName(const AccessChild& child) {
    switch (child.role) {
        case AccessRole::Button: return L"Press";
        case AccessRole::CheckBox: return child.checked ? L"Uncheck" : L"Check";
        default: return nullptr;
    }
}

/// The window's client area. Its lifetime is the process's: the count means
/// nothing, and there is no delete to get wrong.
class WindowObject final : public IAccessible {
public:
    // ── IUnknown ──
    STDMETHODIMP QueryInterface(REFIID iid, void** out) override {
        if (out == nullptr) {
            return E_POINTER;
        }
        if (iid == __uuidof(IUnknown) || iid == __uuidof(IDispatch)
            || iid == __uuidof(IAccessible)) {
            *out = static_cast<IAccessible*>(this);
            return S_OK;
        }
        *out = nullptr;
        return E_NOINTERFACE;
    }
    STDMETHODIMP_(ULONG) AddRef() override { return 2; }
    STDMETHODIMP_(ULONG) Release() override { return 1; }

    // ── IDispatch: nobody scripts this ──
    STDMETHODIMP GetTypeInfoCount(UINT* count) override {
        if (count == nullptr) {
            return E_POINTER;
        }
        *count = 0;
        return S_OK;
    }
    STDMETHODIMP GetTypeInfo(UINT, LCID, ITypeInfo** out) override {
        if (out != nullptr) {
            *out = nullptr;
        }
        return E_NOTIMPL;
    }
    STDMETHODIMP GetIDsOfNames(REFIID, LPOLESTR*, UINT, LCID, DISPID*) override {
        return E_NOTIMPL;
    }
    STDMETHODIMP Invoke(DISPID, REFIID, LCID, WORD, DISPPARAMS*, VARIANT*, EXCEPINFO*,
                        UINT*) override {
        return E_NOTIMPL;
    }

    // ── The tree ──
    STDMETHODIMP get_accParent(IDispatch** out) override {
        if (out == nullptr) {
            return E_POINTER;
        }
        *out = nullptr;
        const ViewPtr view = Current();
        if (!view) {
            return CO_E_OBJNOTCONNECTED;
        }
        return AccessibleObjectFromWindow(view->window, (DWORD) OBJID_WINDOW,
                                          __uuidof(IDispatch), (void**) out);
    }
    STDMETHODIMP get_accChildCount(long* out) override {
        if (out == nullptr) {
            return E_POINTER;
        }
        *out = 0;
        if (!Current()) {
            return CO_E_OBJNOTCONNECTED;
        }
        *out = kAccessCount;
        return S_OK;
    }
    STDMETHODIMP get_accChild(VARIANT which, IDispatch** out) override {
        if (out == nullptr) {
            return E_POINTER;
        }
        *out = nullptr;
        Child child;
        const HRESULT hr = Look(which, child);
        if (FAILED(hr)) {
            return hr;
        }
        // The EDIT is a window, with an object of Windows' own.
        if (child.id == kAccessToken && child->shown() && child.view->token_edit != nullptr) {
            return AccessibleObjectFromWindow(child.view->token_edit, (DWORD) OBJID_WINDOW,
                                              __uuidof(IDispatch), (void**) out);
        }
        return S_FALSE;  // the rest are only numbers
    }

    // ── What each one is ──
    STDMETHODIMP get_accName(VARIANT which, BSTR* out) override {
        Child child;
        const HRESULT hr = LookFor(which, out, child);
        if (FAILED(hr)) {
            return hr;
        }
        if (child.id != kAccessWindow) {
            return GiveText(child->name.c_str(), out);
        }
        // Not GetWindowText, which would send a message and wait for it.
        wchar_t title[128] = {0};
        InternalGetWindowText(child.view->window, title, 128);
        return GiveText(title, out);
    }
    STDMETHODIMP get_accValue(VARIANT which, BSTR* out) override { return Nothing(which, out); }
    STDMETHODIMP get_accDescription(VARIANT which, BSTR* out) override {
        return Nothing(which, out);
    }
    STDMETHODIMP get_accRole(VARIANT which, VARIANT* out) override {
        Child child;
        const HRESULT hr = LookFor(which, out, child);
        if (FAILED(hr)) {
            return hr;
        }
        long role = ROLE_SYSTEM_CLIENT;
        if (child.id != kAccessWindow) {
            switch (child->role) {
                case AccessRole::Progress: role = ROLE_SYSTEM_PROGRESSBAR; break;
                case AccessRole::Button: role = ROLE_SYSTEM_PUSHBUTTON; break;
                case AccessRole::CheckBox: role = ROLE_SYSTEM_CHECKBUTTON; break;
                case AccessRole::Field: role = ROLE_SYSTEM_TEXT; break;
                default: role = ROLE_SYSTEM_STATICTEXT; break;
            }
        }
        GiveChild(role, out);
        return S_OK;
    }
    STDMETHODIMP get_accState(VARIANT which, VARIANT* out) override {
        Child child;
        const HRESULT hr = LookFor(which, out, child);
        if (FAILED(hr)) {
            return hr;
        }
        long state = 0;
        const bool here = child.view->screen.focus == child.id && HasKeyboard(child.view->window);
        if (child.id == kAccessWindow) {
            state = STATE_SYSTEM_FOCUSABLE | (here ? STATE_SYSTEM_FOCUSED : 0)
                  | (IsWindowVisible(child.view->window) ? 0 : STATE_SYSTEM_INVISIBLE);
        } else {
            switch (child->role) {
                case AccessRole::None: state = STATE_SYSTEM_INVISIBLE; break;
                case AccessRole::Text: state = STATE_SYSTEM_READONLY; break;
                case AccessRole::Progress: state = STATE_SYSTEM_READONLY; break;
                case AccessRole::Field:
                    state = STATE_SYSTEM_READONLY | STATE_SYSTEM_FOCUSABLE;
                    break;
                case AccessRole::Button:
                case AccessRole::CheckBox:
                    state = STATE_SYSTEM_FOCUSABLE | (here ? STATE_SYSTEM_FOCUSED : 0)
                          | (child->checked ? STATE_SYSTEM_CHECKED : 0);
                    break;
            }
        }
        GiveChild(state, out);
        return S_OK;
    }
    STDMETHODIMP get_accHelp(VARIANT which, BSTR* out) override { return Nothing(which, out); }
    STDMETHODIMP get_accHelpTopic(BSTR* file, VARIANT which, long* topic) override {
        if (topic != nullptr) {
            *topic = 0;
        }
        return Nothing(which, file);
    }
    STDMETHODIMP get_accKeyboardShortcut(VARIANT which, BSTR* out) override {
        return Nothing(which, out);
    }

    // ── The focus ──
    STDMETHODIMP get_accFocus(VARIANT* out) override {
        if (out == nullptr) {
            return E_POINTER;
        }
        VariantInit(out);
        const ViewPtr view = Current();
        if (!view) {
            return CO_E_OBJNOTCONNECTED;
        }
        if (HasKeyboard(view->window)) {
            GiveChild(view->screen.focus, out);
            return S_OK;
        }
        if (view->token_edit != nullptr && HasKeyboard(view->token_edit)) {
            const HRESULT hr = AccessibleObjectFromWindow(view->token_edit, (DWORD) OBJID_WINDOW,
                                                          __uuidof(IDispatch),
                                                          (void**) &out->pdispVal);
            if (SUCCEEDED(hr)) {
                out->vt = VT_DISPATCH;
            }
            return hr;
        }
        return S_FALSE;
    }
    STDMETHODIMP get_accSelection(VARIANT* out) override {
        if (out == nullptr) {
            return E_POINTER;
        }
        VariantInit(out);
        return Current() ? S_FALSE : CO_E_OBJNOTCONNECTED;
    }

    // ── What each one does ──
    STDMETHODIMP get_accDefaultAction(VARIANT which, BSTR* out) override {
        Child child;
        const HRESULT hr = LookFor(which, out, child);
        if (FAILED(hr) || child.id == kAccessWindow) {
            return FAILED(hr) ? hr : S_FALSE;
        }
        return GiveText(ActionName(*child.operator->()), out);
    }
    STDMETHODIMP accDoDefaultAction(VARIANT which) override {
        Child child;
        const HRESULT hr = Look(which, child);
        if (FAILED(hr)) {
            return hr;
        }
        if (child.id == kAccessWindow || ActionName(*child.operator->()) == nullptr) {
            return DISP_E_MEMBERNOTFOUND;
        }
        return Ask(child, AccessAsk::Press);
    }
    STDMETHODIMP accSelect(long flags, VARIANT which) override {
        Child child;
        const HRESULT hr = Look(which, child);
        if (FAILED(hr)) {
            return hr;
        }
        const bool takes = child.id == kAccessWindow || ActionName(*child.operator->()) != nullptr;
        if (flags != SELFLAG_TAKEFOCUS || !takes) {
            return DISP_E_MEMBERNOTFOUND;
        }
        return Ask(child, AccessAsk::Focus);
    }

    // ── Where they are ──
    STDMETHODIMP accLocation(long* left, long* top, long* width, long* height,
                             VARIANT which) override {
        if (left == nullptr || top == nullptr || width == nullptr || height == nullptr) {
            return E_POINTER;
        }
        *left = *top = *width = *height = 0;
        Child child;
        const HRESULT hr = Look(which, child);
        if (FAILED(hr)) {
            return hr;
        }
        RECT at{};
        if (child.id == kAccessWindow) {
            GetClientRect(child.view->window, &at);
        } else if (child->shown()) {
            at = {child->left, child->top, child->right, child->bottom};
        } else {
            return S_FALSE;
        }
        POINT corner{at.left, at.top};
        if (!ClientToScreen(child.view->window, &corner)) {
            return CO_E_OBJNOTCONNECTED;
        }
        *left = corner.x;
        *top = corner.y;
        *width = at.right - at.left;
        *height = at.bottom - at.top;
        return S_OK;
    }
    STDMETHODIMP accNavigate(long direction, VARIANT from, VARIANT* out) override {
        Child child;
        const HRESULT hr = LookFor(from, out, child);
        if (FAILED(hr)) {
            return hr;
        }
        const bool self = child.id == kAccessWindow;
        long to = 0;
        if (self && (direction == NAVDIR_FIRSTCHILD || direction == NAVDIR_LASTCHILD)) {
            to = AccessStep(child.view->screen, kAccessWindow, direction == NAVDIR_FIRSTCHILD);
        } else if (!self && (direction == NAVDIR_NEXT || direction == NAVDIR_PREVIOUS)) {
            to = AccessStep(child.view->screen, child.id, direction == NAVDIR_NEXT);
        }
        if (to == 0) {
            return S_FALSE;
        }
        GiveChild(to, out);
        return S_OK;
    }
    STDMETHODIMP accHitTest(long x, long y, VARIANT* out) override {
        if (out == nullptr) {
            return E_POINTER;
        }
        VariantInit(out);
        const ViewPtr view = Current();
        if (!view) {
            return CO_E_OBJNOTCONNECTED;
        }
        POINT at{x, y};
        RECT client{};
        if (!ScreenToClient(view->window, &at) || !GetClientRect(view->window, &client)) {
            return CO_E_OBJNOTCONNECTED;
        }
        if (!PtInRect(&client, at)) {
            return S_FALSE;
        }
        long hit = kAccessWindow;
        for (long id = 1; id <= kAccessCount; ++id) {
            const AccessChild* child = view->screen.Find(id);
            if (child != nullptr && child->shown() && at.x >= child->left && at.x < child->right
                && at.y >= child->top && at.y < child->bottom) {
                hit = id;
                break;
            }
        }
        GiveChild(hit, out);
        return S_OK;
    }

    // ── Withdrawn from MSAA; nothing here can be renamed ──
    STDMETHODIMP put_accName(VARIANT, BSTR) override { return E_NOTIMPL; }
    STDMETHODIMP put_accValue(VARIANT, BSTR) override { return E_NOTIMPL; }

private:
    /// The child a call is about, with the view it is in kept while it is
    /// read. `->` only for a child; the window itself has none.
    struct Child {
        ViewPtr view;
        long id = kAccessWindow;
        const AccessChild* child = nullptr;
        const AccessChild* operator->() const { return child; }
    };

    /// What every call starts with: refused once the window has gone, or for
    /// a number no child has.
    static HRESULT Look(const VARIANT& which, Child& child) {
        child.view = Current();
        if (!child.view) {
            return CO_E_OBJNOTCONNECTED;
        }
        if (which.vt != VT_I4) {
            return E_INVALIDARG;
        }
        child.id = which.lVal;
        child.child = child.view->screen.Find(child.id);
        return child.id == kAccessWindow || child.child != nullptr ? S_OK : E_INVALIDARG;
    }
    static HRESULT LookFor(const VARIANT& which, BSTR* out, Child& child) {
        if (out == nullptr) {
            return E_POINTER;
        }
        *out = nullptr;
        return Look(which, child);
    }
    static HRESULT LookFor(const VARIANT& which, VARIANT* out, Child& child) {
        if (out == nullptr) {
            return E_POINTER;
        }
        VariantInit(out);
        return Look(which, child);
    }
    static HRESULT Nothing(const VARIANT& which, BSTR* out) {
        Child child;
        const HRESULT hr = LookFor(which, out, child);
        return FAILED(hr) ? hr : S_FALSE;
    }
    static HRESULT Ask(const Child& child, AccessAsk ask) {
        return PostMessageW(child.view->window, child.view->ask_message, (WPARAM) ask,
                            (LPARAM) child.id) ? S_OK : CO_E_OBJNOTCONNECTED;
    }
};

WindowObject& Object() {
    static WindowObject& object = *new WindowObject;
    return object;
}

/// The texts that are announced as they change say so, as UI Automation asks
/// of them: Narrator passes over a change in anything else. An annotation on
/// the window, as the token field's name is.
void AnnotateLiveTexts(HWND window, bool on) {
    IAccPropServices* services = nullptr;
    if (FAILED(CoCreateInstance(CLSID_AccPropServices, nullptr, CLSCTX_INPROC_SERVER,
                                IID_IAccPropServices, (void**) &services))) {
        media::Log("[window] no accessible annotations, so changes may go unannounced");
        return;
    }
    MSAAPROPID live = LiveSetting_Property_GUID;
    VARIANT polite{};
    polite.vt = VT_I4;
    polite.lVal = 1;  // Polite: after what is being said, not over it.
    for (long id = 1; id <= kAccessCount; ++id) {
        if (!AccessIsLive(id)) {
            continue;
        }
        if (on) {
            services->SetHwndProp(window, (DWORD) OBJID_CLIENT, (DWORD) id, live, polite);
        } else {
            services->ClearHwndProps(window, (DWORD) OBJID_CLIENT, (DWORD) id, &live, 1);
        }
    }
    services->Release();
}

DWORD WinEventFor(AccessEvent event) {
    switch (event) {
        case AccessEvent::Children: return EVENT_OBJECT_REORDER;
        case AccessEvent::Focus: return EVENT_OBJECT_FOCUS;
        case AccessEvent::Name: return EVENT_OBJECT_NAMECHANGE;
        case AccessEvent::State: return EVENT_OBJECT_STATECHANGE;
        case AccessEvent::Announce: break;
    }
    return EVENT_OBJECT_LIVEREGIONCHANGED;
}

}  // namespace

void AccessAttach(HWND window, HWND token_edit, UINT ask_message) {
    auto view = std::make_shared<View>();
    view->window = window;
    view->token_edit = token_edit;
    view->ask_message = ask_message;
    view->screen = MakeAccessScreen({}, kAccessWindow);
    Swap(std::move(view));
    AnnotateLiveTexts(window, true);
}

LRESULT AccessObject(WPARAM wparam) {
    if (!Current()) {
        return 0;
    }
    const LRESULT reply = LresultFromObject(__uuidof(IAccessible), wparam, &Object());
    return FAILED((HRESULT) reply) ? 0 : reply;
}

void AccessPublish(AccessScreen screen, bool focus_came) {
    const ViewPtr before = Current();
    if (!before || (!focus_came && before->screen == screen)) {
        return;
    }
    auto after = std::make_shared<View>(*before);
    after->screen = std::move(screen);
    Swap(after);
    // Published first, and no lock held: a listener inside this process runs
    // within NotifyWinEvent, and asks what the change was.
    bool said_focus = false;
    for (const AccessChange& change : AccessChanges(before->screen, after->screen)) {
        if (change.event == AccessEvent::Focus) {
            // Only while this window has the keyboard: the token's field says
            // its own, and another program's is not this one's to take.
            if (GetFocus() != after->window) {
                continue;
            }
            said_focus = true;
        }
        NotifyWinEvent(WinEventFor(change.event), after->window, OBJID_CLIENT, change.id);
    }
    // Windows said the window has the focus; this is which control in it.
    if (focus_came && !said_focus && after->screen.focus != kAccessWindow
        && GetFocus() == after->window) {
        NotifyWinEvent(EVENT_OBJECT_FOCUS, after->window, OBJID_CLIENT, after->screen.focus);
    }
}

void AccessRetire() {
    const ViewPtr last = Swap(nullptr);
    if (!last) {
        return;
    }
    AnnotateLiveTexts(last->window, false);
    // Clients in other programs: their next call fails without coming here.
    CoDisconnectObject(&Object(), 0);
}

}  // namespace solstream
