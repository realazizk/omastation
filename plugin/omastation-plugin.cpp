// omastation's Hyprland plugin:
// 1. protected windows (no_screen_share) are visible in omastation's own captures
//    of its RDP outputs, and stay hidden in every other capture;
// 2. absolute pointer motion moves the hardware cursor;
// 3. RDP outputs' own frames leave out the software cursor (the client draws it);
// 4. `hyprctl omastation-cursor` reports the cursor image's scale, hotspot and visibility;
// 5. capturing a window whose monitor is gone fails instead of crashing Hyprland;
// 6. so does a capture request (output frame, cursor frame) reaching it after its output went;
// 7. the cursor capture gives the cursor (Hyprland's gives an empty image), so RDP clients
//    draw the real pointer.
// It only loads into the Hyprland build it was compiled for; a hook that cannot
// be installed is skipped.

#include <hyprland/src/plugins/PluginAPI.hpp>
#include <hyprland/src/managers/screenshare/ScreenshareManager.hpp>
#include <hyprland/src/protocols/ImageCaptureSource.hpp>
#include <hyprland/src/protocols/ImageCopyCapture.hpp>
#include <hyprland/src/state/MonitorState.hpp>
#include <hyprland/protocols/ext-image-copy-capture-v1.hpp>
#include <hyprland/src/pointer/PointerManager.hpp>
#include <hyprland/src/protocols/core/Compositor.hpp>
#include <hyprland/src/protocols/core/Seat.hpp>
#include <hyprland/src/render/Texture.hpp>
#include <hyprland/src/render/Renderer.hpp>
#include <hyprland/src/render/pass/ClearPassElement.hpp>
#include <hyprland/src/render/pass/TexPassElement.hpp>
#include <hyprland/src/managers/permissions/DynamicPermissionManager.hpp>
#include <hyprland/src/desktop/view/WLSurface.hpp>
#if __has_include(<hyprland/src/desktop/view/window/Window.hpp>)
#include <hyprland/src/desktop/view/window/Window.hpp>
#else
#include <hyprland/src/desktop/view/Window.hpp>
#endif
#include <hyprland/src/desktop/view/LayerSurface.hpp>
#include <hyprland/src/desktop/state/WindowState.hpp>
#include <hyprland/src/desktop/state/LayerState.hpp>
#include <hyprland/src/output/Monitor.hpp>
#include <hyprland/src/desktop/state/FocusState.hpp>
// Hyprland 0.57 reworked IPC, workspaces and rendering (a render context passed along).
#if __has_include(<hyprland/src/ipc/s2/S2.hpp>)
#define OMASTATION_HL057 1
#endif

#ifdef OMASTATION_HL057
#include <hyprland/src/ipc/s1/S1.hpp>
#include <hyprland/src/ipc/s2/S2.hpp>
static void postIPCEvent(std::string event, std::string data) {
    IPC::Socket2::sock()->postEvent(IPC::Socket2::SEvent{.event = std::move(event), .data = std::move(data)});
}
#else
#include <hyprland/src/managers/EventManager.hpp>
static void postIPCEvent(std::string event, std::string data) {
    g_pEventManager->postEvent(SHyprIPCEvent{.event = std::move(event), .data = std::move(data)});
}
#endif
#include <hyprland/src/event/EventBus.hpp>
#include <hyprland/src/state/WorkspaceState.hpp>
#include <hyprland/src/state/WorkspaceQuery.hpp>
#ifdef OMASTATION_HL057
#include <hyprland/src/workspace/HLWorkspace.hpp>
#else
#include <hyprland/src/desktop/Workspace.hpp>
#endif
#include <hyprland/src/helpers/MiscFunctions.hpp>
#include <hyprland/src/debug/log/Logger.hpp>

#include <cxxabi.h>
#include <elf.h>
#include <link.h>
#include <sys/stat.h>

#include <algorithm>
#include <filesystem>
#include <cstdlib>
#include <cstring>
#include <format>
#include <string>
#include <string_view>
#include <vector>

#ifndef OMASTATION_HYPRLAND_BUILD_ID
#error "build with omastation-plugin-build: it passes the build ID of the Hyprland it builds for"
#endif

// Hyprland 0.57 logs a location apart from the message.
#ifdef OMASTATION_HL057
#define OMA_LOG(level, fmt, ...) Log::logger->log(level, "omastation", fmt __VA_OPT__(, ) __VA_ARGS__)
#else
#define OMA_LOG(level, fmt, ...) Log::logger->log(level, "[omastation] " fmt __VA_OPT__(, ) __VA_ARGS__)
#endif

// Hyprland 0.57 passes a render context to what renders.
#ifdef OMASTATION_HL057
#define OMASTATION_CTX_PARAM Render::CRenderContext &ctx,
#define OMASTATION_CTX_PARAM_TAIL , Render::CRenderContext& ctx
#define OMASTATION_CTX_ARG ctx,
#define OMASTATION_CTX_ARG_TAIL , ctx
#define OMASTATION_CTX_ONLY ctx
#else
#define OMASTATION_CTX_PARAM
#define OMASTATION_CTX_PARAM_TAIL
#define OMASTATION_CTX_ARG
#define OMASTATION_CTX_ARG_TAIL
#define OMASTATION_CTX_ONLY
#endif

// Only this binary's captures see protected windows.
static constexpr const char* OMASTATION_BINARY = "/usr/bin/omastation";

static HANDLE g_handle = nullptr;

// Private members, reached through explicit instantiation ([temp.spec.general]).

template <typename Tag, auto Member>
struct SPrivate {
    friend constexpr auto privateMember(Tag) {
        return Member;
    }
};

struct SFrameSession {
    friend constexpr auto privateMember(SFrameSession);
};
struct SSessionClient {
    friend constexpr auto privateMember(SSessionClient);
};
struct SMonitorStates {
    friend constexpr auto privateMember(SMonitorStates);
};
struct SOnCursorMoved {
    friend constexpr auto privateMember(SOnCursorMoved);
};
struct SManagedSessions {
    friend constexpr auto privateMember(SManagedSessions);
};
struct SSessionType {
    friend constexpr auto privateMember(SSessionType);
};
struct SCursorPending {
    friend constexpr auto privateMember(SCursorPending);
};
struct SCursorClient {
    friend constexpr auto privateMember(SCursorClient);
};
struct SCursorFormat {
    friend constexpr auto privateMember(SCursorFormat);
};
struct SCursorHotspot {
    friend constexpr auto privateMember(SCursorHotspot);
};
struct SCursorBufferSize {
    friend constexpr auto privateMember(SCursorBufferSize);
};
struct SCursorConstraintsChanged {
    friend constexpr auto privateMember(SCursorConstraintsChanged);
};
struct SCursorSource {
    friend constexpr auto privateMember(SCursorSource);
};
struct SSourceMonitor {
    friend constexpr auto privateMember(SSourceMonitor);
};
struct SSourceWindow {
    friend constexpr auto privateMember(SSourceWindow);
};
struct SFrameRequests {
    friend constexpr auto privateMember(SFrameRequests);
};

template struct SPrivate<SFrameSession, &Screenshare::CScreenshareFrame::m_session>;
template struct SPrivate<SSessionClient, &Screenshare::CScreenshareSession::m_client>;
template struct SPrivate<SMonitorStates, &Pointer::CPointerManager::m_monitorStates>;
template struct SPrivate<SOnCursorMoved, &Pointer::CPointerManager::onCursorMoved>;
template struct SPrivate<SManagedSessions, &Screenshare::CScreenshareManager::m_managedSessions>;
template struct SPrivate<SSessionType, &Screenshare::CScreenshareSession::m_type>;
template struct SPrivate<SCursorPending, &Screenshare::CCursorshareSession::m_pendingFrame>;
template struct SPrivate<SCursorClient, &Screenshare::CCursorshareSession::m_client>;
template struct SPrivate<SCursorFormat, &Screenshare::CCursorshareSession::m_format>;
template struct SPrivate<SCursorHotspot, &Screenshare::CCursorshareSession::m_hotspot>;
template struct SPrivate<SCursorBufferSize, &Screenshare::CCursorshareSession::m_bufferSize>;
template struct SPrivate<SCursorConstraintsChanged, &Screenshare::CCursorshareSession::m_constraintsChanged>;
template struct SPrivate<SCursorSource, &CImageCopyCaptureCursorSession::m_source>;
template struct SPrivate<SSourceMonitor, &CImageCaptureSource::m_monitor>;
template struct SPrivate<SSourceWindow, &CImageCaptureSource::m_window>;
template struct SPrivate<SFrameRequests, &CExtImageCopyCaptureFrameV1::requests>;

// ---- hyprctl commands ----

#ifdef OMASTATION_HL057
using CtlCommand = IPC::Socket1::SCommand;
static SP<CtlCommand> registerCtl(const char* name, std::string (*answer)()) {
    return HyprlandAPI::registerHyprCtlCommand(g_handle,
                                               CtlCommand{.name    = name,
                                                          .match   = IPC::Socket1::COMMAND_MATCH_EXACT,
                                                          .handler = [answer](const IPC::Socket1::SRequest&) { return IPC::Socket1::SResponse{answer()}; }});
}
#else
using CtlCommand = SHyprCtlCommand;
static SP<CtlCommand> registerCtl(const char* name, std::string (*answer)()) {
    return HyprlandAPI::registerHyprCtlCommand(g_handle, CtlCommand{.name = name, .exact = true, .fn = [answer](eHyprCtlOutputFormat, std::string) { return answer(); }});
}
#endif

// ---- protected windows ----

namespace Protected {

    // omastation's outputs: RDP-1, RDP-2, ...
    static bool isRdpOutput(const std::string& name) {
        if (!name.starts_with("RDP-") || name.size() == 4)
            return false;
        return std::ranges::all_of(name.substr(4), [](char c) { return c >= '0' && c <= '9'; });
    }

    // The client is OMASTATION_BINARY: same path and same file (device and inode).
    static bool isOmastation(wl_client* client) {
        if (!client)
            return false;
        pid_t pid = 0;
        wl_client_get_credentials(client, &pid, nullptr, nullptr);
        if (pid <= 0)
            return false;
        const auto EXE = binaryNameForWlClient(client);
        if (!EXE || *EXE != OMASTATION_BINARY)
            return false;
        struct stat running, installed;
        if (stat(std::format("/proc/{}/exe", pid).c_str(), &running) != 0 || stat(OMASTATION_BINARY, &installed) != 0)
            return false;
        return running.st_dev == installed.st_dev && running.st_ino == installed.st_ino;
    }

    static bool exempt(Screenshare::CScreenshareFrame* frame) noexcept {
        try {
            // A weak pointer: null once the session is gone.
            const auto* session = (frame->*privateMember(SFrameSession{})).get();
            if (!session)
                return false;
            const auto MONITOR = session->monitor(); // a window capture: the window's output
            if (!MONITOR || !isRdpOutput(MONITOR->m_name))
                return false;
            return isOmastation(session->*privateMember(SSessionClient{}));
        } catch (...) { return false; }
    }

    // Lifts no_screen_share from every window and layer for its lifetime, then
    // restores each one exactly (at setprop priority).
    class CLift {
      public:
        CLift() noexcept {
            try {
                for (const auto& w : Desktop::windowState()->windows()) {
                    if (w && w->m_ruleApplicator)
                        lift(w->m_ruleApplicator->noScreenShare(), w, nullptr);
                }
                for (const auto& l : Desktop::layerState()->layers()) {
                    if (l && l->m_ruleApplicator)
                        lift(l->m_ruleApplicator->noScreenShare(), nullptr, l);
                }
            } catch (...) { restore(); }
        }
        ~CLift() {
            restore();
        }
        CLift(const CLift&)            = delete;
        CLift& operator=(const CLift&) = delete;

      private:
        using CVar = Desktop::Types::COverridableVar<bool>;
        struct SLifted {
            CVar*     var;
            CVar      saved;
            PHLWINDOW window; // kept alive while lifted
            PHLLS     layer;
        };
        std::vector<SLifted> m_lifted;

        void                 lift(CVar& var, PHLWINDOW w, PHLLS l) {
            if (!var.valueOrDefault())
                return;
            m_lifted.push_back({&var, var, std::move(w), std::move(l)});
            var.set(false, Desktop::Types::PRIORITY_SET_PROP);
        }

        void restore() noexcept {
            for (auto& e : m_lifted) {
                try {
                    if (e.saved.hasValue() && e.saved.getPriority() == Desktop::Types::PRIORITY_SET_PROP)
                        e.var->set(e.saved.value(), Desktop::Types::PRIORITY_SET_PROP);
                    else
                        e.var->unset(Desktop::Types::PRIORITY_SET_PROP);
                } catch (...) {}
            }
            m_lifted.clear();
        }
    };

    static CFunctionHook* g_render      = nullptr;
    static CFunctionHook* g_storeTempFB = nullptr;

    using FFrameMethod = void (*)(void*);

    using FFrameRender = void (*)(void* OMASTATION_CTX_PARAM_TAIL);

    static void hkRender(void* frame OMASTATION_CTX_PARAM_TAIL) {
        const auto ORIGINAL = rc<FFrameRender>(g_render->m_original);
        if (!exempt(sc<Screenshare::CScreenshareFrame*>(frame)))
            return ORIGINAL(frame OMASTATION_CTX_ARG_TAIL);
        CLift lift;
        ORIGINAL(frame OMASTATION_CTX_ARG_TAIL);
    }

    static void hkStoreTempFB(void* frame) {
        const auto ORIGINAL = rc<FFrameMethod>(g_storeTempFB->m_original);
        if (!exempt(sc<Screenshare::CScreenshareFrame*>(frame)))
            return ORIGINAL(frame);
        CLift lift;
        ORIGINAL(frame);
    }
}

// ---- absolute motion moves the hardware cursor ----

namespace Cursor {

    static CFunctionHook* g_warpAbsolute = nullptr;

#ifdef OMASTATION_HL057
    using FWarpAbsolute = void (*)(void*, Vector2D, SP<IHID>, WP<Aquamarine::IOutput>);
#define OMASTATION_WARP_PARAMS Vector2D abs, SP<IHID> dev, WP<Aquamarine::IOutput> output
#define OMASTATION_WARP_ARGS abs, dev, output
#else
    using FWarpAbsolute = void (*)(void*, Vector2D, SP<IHID>);
#define OMASTATION_WARP_PARAMS Vector2D abs, SP<IHID> dev
#define OMASTATION_WARP_ARGS abs, dev
#endif

    static void hkWarpAbsolute(void* thisptr, OMASTATION_WARP_PARAMS) {
        auto* const PM = sc<Pointer::CPointerManager*>(thisptr);

        // Outputs entered before this motion.
        std::vector<const void*> entered;
        bool                     known = true;
        try {
            for (const auto& s : PM->*privateMember(SMonitorStates{})) {
                if (s && s->entered)
                    entered.push_back(s.get());
            }
        } catch (...) { known = false; }

        rc<FWarpAbsolute>(g_warpAbsolute->m_original)(thisptr, OMASTATION_WARP_ARGS);

        // The original moves the cursor before rechecking entered outputs:
        // move it again if it entered one.
        try {
            for (const auto& s : PM->*privateMember(SMonitorStates{})) {
                if (known && s && s->entered && std::ranges::find(entered, s.get()) == entered.end()) {
                    (PM->*privateMember(SOnCursorMoved{}))();
                    break;
                }
            }
        } catch (...) {}
    }
}

// ---- no software cursor in RDP outputs' own frames ----
// The RDP client draws the pointer; captures that ask for the cursor still get it.

namespace SoftwareCursor {

    static CFunctionHook* g_render = nullptr;

    using FRender = void (*)(void*, OMASTATION_CTX_PARAM PHLMONITOR, const Time::steady_tp&, CRegion&, std::optional<Vector2D>, bool, bool);

    static void hkRenderSoftwareCursorsFor(void* thisptr, OMASTATION_CTX_PARAM PHLMONITOR monitor, const Time::steady_tp& now, CRegion& damage, std::optional<Vector2D> overridePos, bool screencopy,
                                           bool forceRender) {
        bool rdp = false;
        try {
            rdp = monitor && monitor->m_name.starts_with("RDP-");
        } catch (...) {}
        // This frame has no cursor: a capture asking for one must render it.
        if (!rdp || screencopy)
            return rc<FRender>(g_render->m_original)(thisptr, OMASTATION_CTX_ARG monitor, now, damage, overridePos, screencopy, forceRender || rdp);
        // Not drawn, but the cursor surface still gets its frame event.
        try {
            const auto& IMAGE = sc<Pointer::CPointerManager*>(thisptr)->currentCursorImage();
            if (IMAGE.surface && IMAGE.surface->resource())
                IMAGE.surface->resource()->frame(now);
        } catch (...) {}
    }
}

// ---- capturing a window whose monitor is gone ----
// A window can still point at a monitor that is gone: an RDP output removed, or a
// monitor unplugged, while it was on it. Hyprland's capture session reads that
// monitor and crashes (a live window preview after an RDP session ended): the
// session is stopped instead, and the capture fails.

namespace GoneMonitor {

    static CFunctionHook* g_init       = nullptr;
    static CFunctionHook* g_getSession = nullptr;

    using FInit       = void (*)(void*);
    using FGetSession = WP<Screenshare::CScreenshareSession> (*)(void*, wl_client*, PHLWINDOW);

    static void hkInit(void* thisptr) {
        auto* const SESSION = sc<Screenshare::CScreenshareSession*>(thisptr);
        bool        gone    = false;
        try {
            gone = !SESSION->monitor();
        } catch (...) {}
        if (!gone)
            return rc<FInit>(g_init->m_original)(thisptr);
        OMA_LOG(Log::ERR, "a client asked to capture a window whose monitor is gone: capture stopped");
        SESSION->stop();
    }

    // A session stopped while it was created did so before Hyprland listened for its
    // stop: it would be handed out for every later capture of that window. Stopped
    // sessions go first.
    static WP<Screenshare::CScreenshareSession> hkGetSession(void* thisptr, wl_client* client, PHLWINDOW window) {
        try {
            auto& managed = sc<Screenshare::CScreenshareManager*>(thisptr)->*privateMember(SManagedSessions{});
            std::erase_if(managed, [](const auto& s) { return !s || !s->m_session || !s->m_session->isActive(); });
        } catch (...) {}
        return rc<FGetSession>(g_getSession->m_original)(thisptr, client, window);
    }
}

// ---- capture requests for an output that is gone ----
// A capture request can reach Hyprland after its output went: an RDP output removed
// while a client's next frame was on its way, a monitor unplugged or disabled. Hyprland
// 0.56 then reads the gone monitor, or renders through it, and crashes. Instead:
// a. a new frame of a stopped output session gets the normal transform (the
//    frame's constructor reads it); capturing it then fails with `stopped`;
// b. a cursor session's pending frame, copied at the next cursor change through
//    its monitor, fails (in CursorCapture::hkCopy);
// c. a cursor frame captured on a gone output (whose capture reads a window the
//    output source does not have) fails with `stopped`.

namespace GoneOutput {

    static CFunctionHook* g_transform   = nullptr;
    static CFunctionHook* g_cursorFrame = nullptr;

    // Removed, though something may still hold it, or disabled: rendering through a disabled
    // monitor crashes as well (upstream #16533).
    static bool gone(const PHLMONITOR& monitor) {
        return !monitor || !State::monitorState()->contains(monitor) || !monitor->m_enabled;
    }

    static void report(std::string_view what) {
        OMA_LOG(Log::ERR, "{} of an output that is gone or disabled: failed instead of crashing Hyprland", what);
    }

    using FTransform = wl_output_transform (*)(const void*);

    static wl_output_transform hkTransform(const void* thisptr) {
        try {
            const auto* frame   = sc<const Screenshare::CScreenshareFrame*>(thisptr);
            const auto* session = (frame->*privateMember(SFrameSession{})).get();
            if (!session)
                return WL_OUTPUT_TRANSFORM_NORMAL;
            const auto TYPE = session->*privateMember(SSessionType{});
            if ((TYPE == Screenshare::SHARE_MONITOR || TYPE == Screenshare::SHARE_REGION) && !session->monitor()) {
                report("a new frame");
                return WL_OUTPUT_TRANSFORM_NORMAL;
            }
        } catch (...) {}
        return rc<FTransform>(g_transform->m_original)(thisptr);
    }

    // The cursor session's source: an output that is gone, or a window without one.
    static bool sourceGone(CImageCopyCaptureCursorSession* session) {
        const auto& SOURCE = session->*privateMember(SCursorSource{});
        if (!SOURCE)
            return true;
        const auto& MONITOR = SOURCE.get()->*privateMember(SSourceMonitor{});
        if (!MONITOR.expired())
            return gone(MONITOR.lock());
        const auto& WINDOW = SOURCE.get()->*privateMember(SSourceWindow{});
        return WINDOW.expired() || gone(WINDOW->m_monitor.lock());
    }

    using FCursorFrame = void (*)(void*, SP<CExtImageCopyCaptureFrameV1>);

    // The original sets the frame's handlers; its capture handler runs only while the source is there.
    static void hkCursorCreateFrame(void* thisptr, SP<CExtImageCopyCaptureFrameV1> resource) {
        rc<FCursorFrame>(g_cursorFrame->m_original)(thisptr, resource);
        try {
            if (!resource)
                return;
            auto& requests = resource.get()->*privateMember(SFrameRequests{});
            auto  capture  = std::move(requests.capture);
            if (!capture)
                return;
            auto* const SESSION = sc<CImageCopyCaptureCursorSession*>(thisptr);
            resource->setCapture([SESSION, capture = std::move(capture)](CExtImageCopyCaptureFrameV1* frame) {
                bool isGone = false;
                try {
                    isGone = sourceGone(SESSION);
                } catch (...) {}
                if (!isGone)
                    return capture(frame);
                report("a cursor frame");
                frame->sendFailed(EXT_IMAGE_COPY_CAPTURE_FRAME_V1_FAILURE_REASON_STOPPED);
            });
        } catch (...) {}
    }
}

// ---- the cursor capture gives the cursor ----
// Hyprland 0.56's cursor capture (ext-image-copy-capture's cursor session) gives an empty image
// of every cursor, so the pointer would be painted into the frames: its constraints follow theme
// cursors only, it draws only an image that is a theme buffer and a client's surface at once
// (never the case), and it draws with the monitor's projection, in which a cursor-sized box
// covers a fraction of a pixel. Instead:
// a. the constraints follow every cursor: a theme cursor's size and format, a client's cursor
//    surface's size in ARGB8888 (it is drawn into the capture buffer);
// b. the cursor is drawn whole into the capture buffer, projected onto the buffer itself: a
//    theme cursor, or a client's cursor surface whether its buffer is shm or on the GPU;
// c. a theme cursor is copied straight into a shm capture buffer, without the GPU;
// d. a frame pending across a change of the cursor's size fails instead of taking the new image
//    cropped or padded: the client captures again, into a buffer of the new size.
// Hyprland runs the session's copy at every cursor change (a new cursor, a cursor surface's
// commit, its hiding): an image follows each change at once.

namespace CursorCapture {

    static CFunctionHook* g_constraints = nullptr;
    static CFunctionHook* g_render      = nullptr;
    static CFunctionHook* g_copy        = nullptr;

    using CSession = Screenshare::CCursorshareSession;

    static bool allowed(CSession* session) {
        return g_pDynamicPermissionManager->clientPermissionMode(session->*privateMember(SCursorClient{}), PERMISSION_TYPE_CURSOR_POS) == PERMISSION_RULE_ALLOW_MODE_ALLOW;
    }

    // In place of calculateConstraints(). No cursor (hidden): the constraints stay, and
    // render() draws it transparent.
    static void hkCalculateConstraints(void* thisptr) {
        auto* const SESSION                                  = sc<CSession*>(thisptr);
        SESSION->*privateMember(SCursorConstraintsChanged{}) = true;
        const auto& IMAGE                                    = Pointer::mgr()->currentCursorImage();
        DRMFormat   format                                   = DRM_FORMAT_ARGB8888;
        if (IMAGE.pBuffer) {
            const auto SHM = IMAGE.pBuffer->shm();
            if (!SHM.success) // theme cursors are shm
                return;
            format = SHM.format;
        } else if (!IMAGE.surface || IMAGE.size.x <= 0 || IMAGE.size.y <= 0)
            return;
        SESSION->*privateMember(SCursorFormat{})     = format;
        SESSION->*privateMember(SCursorHotspot{})    = IMAGE.hotspot;
        SESSION->*privateMember(SCursorBufferSize{}) = IMAGE.size;
    }

    // In place of render(), between copy()'s begin and end of rendering into the buffer.
    static void hkRender(void* thisptr OMASTATION_CTX_PARAM_TAIL) {
        auto* const    SESSION  = sc<CSession*>(thisptr);
        const Vector2D SIZE     = SESSION->*privateMember(SCursorBufferSize{});
        const auto&    PENDING  = SESSION->*privateMember(SCursorPending{});
        const bool     OVERLAPS = Pointer::mgr()->getCursorBoxGlobal().overlaps(PENDING.sourceBoxCallback());
        auto&          renderer = *g_pHyprRenderer;
#ifdef OMASTATION_HL057
        auto& data = ctx.m_data;
#else
        auto& data = renderer.m_renderData;
#endif

        data.fbSize = SIZE;
        renderer.setProjectionType(OMASTATION_CTX_ARG Render::RPT_EXPORT);
        data.transformDamage = false;
        renderer.setViewport(0, 0, SIZE.x, SIZE.y);
        renderer.startRenderPass(OMASTATION_CTX_ONLY);
        if (!allowed(SESSION) || !OVERLAPS)
            renderer.draw(OMASTATION_CTX_ARG CClearPassElement::SClearData{Colors::BLACK}); // as Hyprland: not allowed, or not on the captured output
        else if (const auto TEX = Pointer::mgr()->getCurrentCursorTexture(); !TEX)
            renderer.draw(OMASTATION_CTX_ARG CClearPassElement::SClearData{{0, 0, 0, 0}}); // hidden
        else {
            // Over transparent: the buffer holds an older image, or nothing yet. A texture is
            // drawn only inside the damage given with it.
            renderer.draw(OMASTATION_CTX_ARG CClearPassElement::SClearData{{0, 0, 0, 0}});
            renderer.draw(OMASTATION_CTX_ARG CTexPassElement::SRenderData{.tex = TEX, .box = {{}, TEX->m_size}}, CRegion{CBox{{}, SIZE}});
        }
        data.blockScreenShader = true;
    }

    // A theme cursor into a shm capture buffer of its size; false when it has to be drawn.
    static bool copyTheme(CSession* session) {
        auto&       pending = session->*privateMember(SCursorPending{});
        const auto& IMAGE   = Pointer::mgr()->currentCursorImage();
        if (!IMAGE.pBuffer || !pending.buffer || !pending.callback || !pending.monitor || !pending.sourceBoxCallback || !allowed(session) ||
            !Pointer::mgr()->getCursorBoxGlobal().overlaps(pending.sourceBoxCallback()))
            return false;
        const auto SRC = IMAGE.pBuffer->shm();
        const auto DST = pending.buffer->shm();
        if (!SRC.success || !DST.success || SRC.format != DRM_FORMAT_ARGB8888 || DST.format != SRC.format || SRC.size != DST.size || SRC.size.x <= 0 ||
            SRC.size.y <= 0)
            return false;
        const size_t ROW = sc<size_t>(SRC.size.x) * 4, ROWS = sc<size_t>(SRC.size.y);
        if (sc<size_t>(SRC.stride) < ROW || sc<size_t>(DST.stride) < ROW)
            return false;
        // A theme buffer's length is one row, though it maps them all.
        auto [src, srcFormat, srcLen] = IMAGE.pBuffer->beginDataPtr(0);
        auto [dst, dstFormat, dstLen] = pending.buffer->beginDataPtr(0);
        const bool COPIED             = src && dst && dstLen >= (ROWS - 1) * DST.stride + ROW;
        if (COPIED) {
            for (size_t y = 0; y < ROWS; ++y)
                std::memcpy(dst + y * DST.stride, src + y * SRC.stride, ROW);
        }
        IMAGE.pBuffer->endDataPtr();
        pending.buffer->endDataPtr();
        if (!COPIED)
            return false;
        auto callback                                        = pending.callback;
        pending.pending                                      = false;
        session->*privateMember(SCursorConstraintsChanged{}) = false;
        callback(Screenshare::RESULT_TIMESTAMP);
        callback(Screenshare::RESULT_COPIED);
        return true;
    }

    using FCopy = bool (*)(void*);

    static bool hkCopy(void* thisptr) {
        auto* const SESSION = sc<CSession*>(thisptr);
        try {
            const auto& PENDING = SESSION->*privateMember(SCursorPending{});
            if (PENDING.monitor && GoneOutput::gone(PENDING.monitor)) {
                GoneOutput::report("a cursor image");
                return false;
            }
            // share() takes buffers of the current size only: this frame was pending across a change.
            if (PENDING.buffer && PENDING.buffer->size != SESSION->*privateMember(SCursorBufferSize{}))
                return false;
            if (copyTheme(SESSION))
                return true;
        } catch (...) {}
        return rc<FCopy>(g_copy->m_original)(thisptr);
    }
}

// In the plugin description; omastation checks for it in `hyprctl plugin list`.
static constexpr const char* RDP_CURSOR_MARKER = "[rdp-frames-without-cursor]";

// ---- `hyprctl omastation-cursor` ----
// "SCALE HOTSPOT_X HOTSPOT_Y WIDTH HEIGHT SHOWN" of the current cursor image. The
// capture protocol gives the hotspot in logical units; this gives it in image
// pixels. SHOWN is 0 when Hyprland draws no visible cursor.

namespace CursorInfo {

    static SP<CtlCommand> g_command;

    // Any non-transparent pixel in a 32 bpp image with alpha in the high byte.
    static bool anyAlpha(const uint8_t* data, size_t stride, size_t w, size_t h) {
        for (size_t y = 0; y < h; ++y) {
            const auto* row = data + y * stride;
            for (size_t x = 0; x < w; ++x) {
                if (row[x * 4 + 3])
                    return true;
            }
        }
        return false;
    }

    // Whether Hyprland draws a visible cursor image; non-shm surfaces count as shown.
    static bool shown(const Pointer::CPointerManager::SCursorImage& IMAGE) {
        if (IMAGE.pBuffer) {
            const auto SHM = IMAGE.pBuffer->shm();
            if (!SHM.success || (SHM.format != DRM_FORMAT_ARGB8888 && SHM.format != DRM_FORMAT_ABGR8888) || SHM.size.x <= 0 || SHM.size.y <= 0 ||
                SHM.stride < SHM.size.x * 4)
                return true;
            // beginDataPtr's length is one row for theme buffers: use stride x height.
            auto [data, fmt, len] = IMAGE.pBuffer->beginDataPtr(0);
            const bool ANY        = !data || anyAlpha(data, sc<size_t>(SHM.stride), sc<size_t>(SHM.size.x), sc<size_t>(SHM.size.y));
            IMAGE.pBuffer->endDataPtr();
            return ANY;
        }
        const auto SURFACE = IMAGE.surface.lock();
        const auto RES     = SURFACE ? SURFACE->resource() : nullptr;
        if (!RES || !RES->m_current.texture)
            return false;
        const auto& TEX = RES->m_current.texture;
        if (!TEX->m_isSynchronous || !RES->m_role || RES->m_role->role() != SURFACE_ROLE_CURSOR ||
            (TEX->m_drmFormat != 0 && TEX->m_drmFormat != DRM_FORMAT_ARGB8888 && TEX->m_drmFormat != DRM_FORMAT_ABGR8888))
            return true;
        // The committed shm buffer (stride x height bytes).
        const auto&  PIXELS = CCursorSurfaceRole::cursorPixelData(RES);
        const size_t W = sc<size_t>(RES->m_current.bufferSize.x), H = sc<size_t>(RES->m_current.bufferSize.y);
        if (W == 0 || H == 0 || PIXELS.size() % H != 0 || PIXELS.size() / H < W * 4)
            return true;
        return anyAlpha(PIXELS.data(), PIXELS.size() / H, W, H);
    }

    static std::string answer() {
        try {
            const auto&  IMAGE = Pointer::mgr()->currentCursorImage();
            const double SCALE = IMAGE.scale > 0.F ? IMAGE.scale : 1.0;
            return std::format("{} {} {} {} {} {}", SCALE, IMAGE.hotspot.x * SCALE, IMAGE.hotspot.y * SCALE, IMAGE.size.x, IMAGE.size.y, shown(IMAGE) ? 1 : 0);
        } catch (...) { return "error"; }
    }
}

// ---- `hyprctl omastation-announce` ----
//
// The focused monitor and the workspace it shows, said again as Hyprland's own events. A
// workspace switch reaches socket2 without the monitor that switched, and Quickshell (so
// Omarchy's bar) credits it to the one it thinks has focus. omastation moves the desk's
// workspaces to an RDP output one by one, the desk monitor switching to the next as each goes,
// and the bar came out showing a workspace another monitor showed until the next switch (none of
// 1-5 lit, a stray number after them). Asked once things have settled: `focusedmon` sets the
// focused monitor and what it shows, and a `workspacev2` from it has Omarchy's bar ask Hyprland.
//
// Hyprland makes workspaces along the way too: the one a new output starts on, the ones a monitor
// falls back to as its own goes, all destroyed again a moment later. An answer to a refresh that
// Quickshell asked for before such a destruction names one as a monitor's workspace and makes it
// again, and its refreshes never drop one (a stray number after a click). So the workspaces made
// lately that are gone are said to be destroyed again first.

#ifdef OMASTATION_HL057
#define OMASTATION_WORKSPACE_CREATED createdLate
#else
#define OMASTATION_WORKSPACE_CREATED created
#endif

// Hyprland 0.57 addresses workspaces by name in its events and queries, 0.56 by number.
namespace WorkspaceCompat {
#ifdef OMASTATION_HL057
    using Key = std::string;
    static bool special(const PHLWORKSPACE& ws) {
        return ws->type() == Workspace::eWorkspaceType::SPECIAL;
    }
    static Key key(const PHLWORKSPACE& ws) {
        return ws->addressableName();
    }
    static std::string name(const PHLWORKSPACE& ws) {
        return ws->displayName();
    }
    static std::string address(const Key& key) {
        return key;
    }
    static bool exists(const Key& key) {
        return !!State::workspaceState()->query().address(key).run();
    }
    // Hyprland 0.57's own focusedmon and workspace events carry the address.
    static std::string shortName(const PHLWORKSPACE& ws) {
        return ws->addressableName();
    }
#else
    using Key = WORKSPACEID;
    static bool special(const PHLWORKSPACE& ws) {
        return ws->m_isSpecialWorkspace;
    }
    static Key key(const PHLWORKSPACE& ws) {
        return ws->m_id;
    }
    static std::string name(const PHLWORKSPACE& ws) {
        return ws->m_name;
    }
    static std::string address(const Key& key) {
        return std::to_string(key);
    }
    static bool exists(const Key& key) {
        return !!State::workspaceState()->query().id(key).run();
    }
    static std::string shortName(const PHLWORKSPACE& ws) {
        return ws->m_name;
    }
#endif
}

namespace Announce {

    static SP<CtlCommand> g_command;

    struct SMade {
        WorkspaceCompat::Key                  id;
        std::string                           name;
        std::chrono::steady_clock::time_point at;
    };
    static std::vector<SMade>  g_made;
    static CHyprSignalListener g_onCreated;
    // Longer than an RDP connect or disconnect takes, the announce coming 800 ms after it.
    constexpr auto MADE_WINDOW = std::chrono::seconds(30);

    static void onCreated(PHLWORKSPACEREF ref) {
        const auto WS = ref.lock();
        if (!WS || WorkspaceCompat::special(WS))
            return;
        const auto NOW = std::chrono::steady_clock::now();
        std::erase_if(g_made, [&](const SMade& made) { return NOW - made.at > MADE_WINDOW; });
        if (g_made.size() < 64)
            g_made.push_back({.id = WorkspaceCompat::key(WS), .name = WorkspaceCompat::name(WS), .at = NOW});
    }

    // Those made lately and gone since, each once.
    static void sayDestroyed() {
        std::vector<WorkspaceCompat::Key> said;
        for (const auto& made : g_made) {
            if (std::ranges::find(said, made.id) != said.end() || WorkspaceCompat::exists(made.id))
                continue;
            said.push_back(made.id);
#ifdef OMASTATION_HL057
            postIPCEvent("destroyworkspace", made.id);
#else
            postIPCEvent("destroyworkspace", made.name);
#endif
            postIPCEvent("destroyworkspacev2", WorkspaceCompat::address(made.id) + "," + made.name);
        }
        g_made.clear();
    }

    static std::string answer() {
        sayDestroyed();
        const auto MON = Desktop::focusState()->monitor();
        if (!MON || !MON->m_activeWorkspace)
            return "no focused monitor";
        const auto WS = MON->m_activeWorkspace;
        const auto ADDRESS = WorkspaceCompat::address(WorkspaceCompat::key(WS));
        postIPCEvent("focusedmon", MON->m_name + "," + WorkspaceCompat::shortName(WS));
        postIPCEvent("focusedmonv2", MON->m_name + "," + ADDRESS);
        postIPCEvent("workspace", WorkspaceCompat::shortName(WS));
        postIPCEvent("workspacev2", ADDRESS + "," + WorkspaceCompat::name(WS));
        return "ok";
    }
}

// ---- loading ----

// GNU build ID of the running Hyprland executable, lowercase hex.
static std::string runningBuildId() {
    std::string id;
    dl_iterate_phdr(
        [](dl_phdr_info* info, size_t, void* data) -> int {
            auto* out = sc<std::string*>(data);
            for (int i = 0; i < info->dlpi_phnum; i++) {
                const auto& ph = info->dlpi_phdr[i];
                if (ph.p_type != PT_NOTE)
                    continue;
                const auto* p   = rc<const unsigned char*>(info->dlpi_addr + ph.p_vaddr);
                const auto* end = p + ph.p_memsz;
                while (p + sizeof(ElfW(Nhdr)) <= end) {
                    ElfW(Nhdr) nh;
                    std::memcpy(&nh, p, sizeof(nh));
                    const auto* name = p + sizeof(nh);
                    const auto* desc = name + ((nh.n_namesz + 3) & ~3u);
                    if (desc + nh.n_descsz > end)
                        break;
                    if (nh.n_type == NT_GNU_BUILD_ID && nh.n_namesz == 4 && std::memcmp(name, "GNU", 4) == 0) {
                        for (size_t k = 0; k < nh.n_descsz; k++)
                            *out += std::format("{:02x}", desc[k]);
                        return 1;
                    }
                    p = desc + ((nh.n_descsz + 3) & ~3u);
                }
            }
            return 1; // the executable is the first object
        },
        &id);
    return id;
}

static std::string demangle(const std::string& mangled) {
    int         status = 0;
    char*       out    = abi::__cxa_demangle(mangled.c_str(), nullptr, nullptr, &status);
    std::string result = status == 0 && out ? out : "";
    std::free(out);
    return result;
}

// Hooks the function with exactly this demangled name, or logs and returns null.
// The name is checked against the match's own symbol: Hyprland's demangled names
// shift past a symbol it cannot resolve (inotify_init1@GLIBC_2.9 for "init"), and
// would name another match's function.
static CFunctionHook* hookOrSkip(const std::string& demangled, const void* destination, std::string_view feature) {
    const auto                  NAME = demangled.substr(0, demangled.find('('));
    const auto                  BARE = NAME.substr(NAME.rfind(':') + 1);
    std::vector<SFunctionMatch> matches;
    try {
        matches = HyprlandAPI::findFunctionsByName(g_handle, BARE);
    } catch (const std::exception& e) {
        OMA_LOG(Log::ERR, "cannot look up {}: {}; {} is off", demangled, e.what(), feature);
        return nullptr;
    }
    for (const auto& m : matches) {
        if (demangle(m.signature) != demangled)
            continue;
        auto* hook = HyprlandAPI::createFunctionHook(g_handle, m.address, destination);
        if (hook && hook->hook())
            return hook;
        if (hook)
            HyprlandAPI::removeFunctionHook(g_handle, hook);
        OMA_LOG(Log::ERR, "cannot hook {}: {} is off", demangled, feature);
        return nullptr;
    }
    OMA_LOG(Log::ERR, "{} not found: {} is off", demangled, feature);
    return nullptr;
}

#ifdef OMASTATION_HL057
#define OMASTATION_HL057_OR(a, b) a
#else
#define OMASTATION_HL057_OR(a, b) b
#endif

APICALL EXPORT std::string PLUGIN_API_VERSION() {
    return HYPRLAND_API_VERSION;
}

APICALL EXPORT PLUGIN_DESCRIPTION_INFO PLUGIN_INIT(HANDLE handle) {
    g_handle = handle;

    // Class layouts come from the headers it was built with: only that exact build will do.
    const auto RUNNING = runningBuildId();
    if (RUNNING != OMASTATION_HYPRLAND_BUILD_ID)
        throw std::runtime_error(std::format("omastation plugin: built for another Hyprland (build {}, running {}): log in again after a Hyprland update, or rebuild it "
                                             "(sudo /usr/lib/omastation/omastation-plugin-build)",
                                             OMASTATION_HYPRLAND_BUILD_ID, RUNNING.empty() ? "unknown" : RUNNING));
    if (std::string_view{__hyprland_api_get_hash()} != __hyprland_api_get_client_hash())
        throw std::runtime_error("omastation plugin: built against other Hyprland headers than this Hyprland's");
    // Hooks are found through the executable's symbols, gone once it is replaced on disk.
    std::error_code ec;
    if (const auto EXE = std::filesystem::canonical("/proc/self/exe", ec); ec || EXE.empty())
        throw std::runtime_error("omastation plugin: Hyprland's executable was replaced on disk (updated or reinstalled): log in again");

    Protected::g_render      = hookOrSkip(OMASTATION_HL057_OR("Screenshare::CScreenshareFrame::render(Render::CRenderContext&)", "Screenshare::CScreenshareFrame::render()"), rc<const void*>(&Protected::hkRender), "showing protected windows to omastation");
    Protected::g_storeTempFB = hookOrSkip("Screenshare::CScreenshareFrame::storeTempFB()", rc<const void*>(&Protected::hkStoreTempFB),
                                          "showing protected windows to omastation while a permission prompt is open");
    Cursor::g_warpAbsolute   = hookOrSkip(OMASTATION_HL057_OR("Pointer::CPointerManager::warpAbsolute(Hyprutils::Math::Vector2D, Hyprutils::Memory::CSharedPointer<IHID>, "
                                                                     "Hyprutils::Memory::CWeakPointer<Aquamarine::IOutput>)",
                                                                     "Pointer::CPointerManager::warpAbsolute(Hyprutils::Math::Vector2D, Hyprutils::Memory::CSharedPointer<IHID>)"),
                                          rc<const void*>(&Cursor::hkWarpAbsolute), "the hardware cursor fix for absolute motion");
    SoftwareCursor::g_render = hookOrSkip(OMASTATION_HL057_OR("Pointer::CPointerManager::renderSoftwareCursorsFor(Render::CRenderContext&, ", "Pointer::CPointerManager::renderSoftwareCursorsFor(") "Hyprutils::Memory::CSharedPointer<Monitor::CMonitor>, "
                                          "std::chrono::time_point<std::chrono::_V2::steady_clock, std::chrono::duration<long, std::ratio<1l, 1000000000l> > > const&, "
                                          "Hyprutils::Math::CRegion&, std::optional<Hyprutils::Math::Vector2D>, bool, bool)",
                                          rc<const void*>(&SoftwareCursor::hkRenderSoftwareCursorsFor), "RDP outputs' frames without the cursor (client-drawn pointers)");
    GoneMonitor::g_init = hookOrSkip("Screenshare::CScreenshareSession::init()", rc<const void*>(&GoneMonitor::hkInit), "the fix for capturing a window whose monitor is gone");
    // Only needed with the fix: it drops the sessions the fix stops.
    if (GoneMonitor::g_init)
        GoneMonitor::g_getSession = hookOrSkip("Screenshare::CScreenshareManager::getManagedSession(wl_client*, Hyprutils::Memory::CSharedPointer<Desktop::View::CWindow>)",
                                               rc<const void*>(&GoneMonitor::hkGetSession), "capturing again a window whose monitor came back");

    GoneOutput::g_transform   = hookOrSkip("Screenshare::CScreenshareFrame::transform() const", rc<const void*>(&GoneOutput::hkTransform),
                                           "the fix for a new frame of an output that is gone");
    GoneOutput::g_cursorFrame = hookOrSkip("CImageCopyCaptureCursorSession::createFrame(Hyprutils::Memory::CSharedPointer<CExtImageCopyCaptureFrameV1>)",
                                           rc<const void*>(&GoneOutput::hkCursorCreateFrame), "the fix for a cursor frame of an output that is gone");

    CursorCapture::g_render = hookOrSkip(OMASTATION_HL057_OR("Screenshare::CCursorshareSession::render(Render::CRenderContext&)", "Screenshare::CCursorshareSession::render()"), rc<const void*>(&CursorCapture::hkRender), "the cursor capture's images");
    // Without the drawing fix the images stay empty, whatever their constraints.
    if (CursorCapture::g_render)
        CursorCapture::g_constraints = hookOrSkip("Screenshare::CCursorshareSession::calculateConstraints()", rc<const void*>(&CursorCapture::hkCalculateConstraints),
                                                  "the cursor capture's images of client cursors");
    CursorCapture::g_copy = hookOrSkip("Screenshare::CCursorshareSession::copy()", rc<const void*>(&CursorCapture::hkCopy),
                                       "the fix for a cursor image of an output that is gone, and copying theme cursors without the GPU");

    if (!Protected::g_render && !Protected::g_storeTempFB && !Cursor::g_warpAbsolute && !SoftwareCursor::g_render && !GoneMonitor::g_init && !GoneOutput::g_transform &&
        !GoneOutput::g_cursorFrame && !CursorCapture::g_render && !CursorCapture::g_copy)
        throw std::runtime_error("omastation plugin: none of its hooks could be installed");

    try {
        CursorInfo::g_command = registerCtl("omastation-cursor", CursorInfo::answer);
    } catch (...) { CursorInfo::g_command = nullptr; }
    if (!CursorInfo::g_command)
        OMA_LOG(Log::ERR, "cannot register `hyprctl omastation-cursor`: RDP pointer hotspots are estimated");
    try {
        Announce::g_command = registerCtl("omastation-announce", Announce::answer);
    } catch (...) { Announce::g_command = nullptr; }
    if (!Announce::g_command)
        OMA_LOG(Log::ERR, "cannot register `hyprctl omastation-announce`: bars may show the wrong workspace after an RDP connect");
    else
        Announce::g_onCreated = Event::bus()->m_events.workspace.OMASTATION_WORKSPACE_CREATED.listen([](PHLWORKSPACEREF ws) { Announce::onCreated(ws); });

    OMA_LOG(Log::INFO,
                     "loaded for Hyprland build {}: protected windows {}, absolute motion cursor fix {}, RDP frames without the cursor {}, "
                     "capturing windows of a gone monitor fix {}, capture requests for a gone output fix {}/{}/{} (frame/cursor image/cursor frame), "
                     "cursor capture images {}/{}/{} (drawn/client cursors/theme cursors copied)",
                     RUNNING, Protected::g_render ? "on" : "off", Cursor::g_warpAbsolute ? "on" : "off", SoftwareCursor::g_render ? "on" : "off",
                     GoneMonitor::g_init ? "on" : "off", GoneOutput::g_transform ? "on" : "off", CursorCapture::g_copy ? "on" : "off",
                     GoneOutput::g_cursorFrame ? "on" : "off", CursorCapture::g_render ? "on" : "off", CursorCapture::g_constraints ? "on" : "off",
                     CursorCapture::g_copy ? "on" : "off");
    std::string description = "protected windows for omastation's capture of its outputs; absolute motion moves the hardware cursor";
    if (SoftwareCursor::g_render)
        description += std::string{"; RDP outputs' frames without the cursor "} + RDP_CURSOR_MARKER;
    return {"omastation", description, "omastation", "1"};
}

APICALL EXPORT void PLUGIN_EXIT() {
    // Hyprland removes the hooks itself. The capture handlers hkCursorCreateFrame set on frames
    // still pending stay: an unload with such a frame outstanding is unsafe.
    // The event bus does not know plugins: its listener goes before the code it calls.
    Announce::g_onCreated.reset();
    Announce::g_made.clear();
}
