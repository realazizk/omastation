#include <core/output.h>
#include <main.h>
#include <plugin.h>
#include <pluginmanager.h>
#include <scene/scene.h>
#include <scene/workspacescene.h>
#include <wayland/clientconnection.h>
#include <wayland/screencast_v1.h>
#include <wayland/xdgsystembell_v1.h>
#include <window.h>

#include <QByteArray>
#include <QCoreApplication>
#include <QDBusConnection>
#include <QDBusMessage>
#include <QEvent>
#include <QHash>
#include <QLoggingCategory>
#include <QMetaObject>
#include <QPointer>
#include <QSet>
#include <QString>
#include <QStringView>
#include <QTimer>
#include <QVector>

#include <dlfcn.h>
#include <sys/stat.h>
#include <unistd.h>

#include <cstdint>
#include <cstring>
#include <functional>
#include <memory>
#include <optional>
#include <type_traits>

#ifndef OMASTATION_BINARY
#define OMASTATION_BINARY "/usr/bin/omastation"
#endif

Q_LOGGING_CATEGORY(OMASTATION_KWIN, "omastation.kwin", QtInfoMsg)

namespace
{

template<typename Tag, auto Member>
struct PrivateAccess
{
    friend constexpr auto privateMember(Tag)
    {
        return Member;
    }
};

struct PluginManagerPluginsTag
{
    friend constexpr auto privateMember(PluginManagerPluginsTag);
};

template struct PrivateAccess<PluginManagerPluginsTag, &KWin::PluginManager::m_plugins>;

struct SceneViewAccess : KWin::SceneView
{
    static QList<std::function<bool(KWin::Window *)>> &windowFilters(KWin::SceneView *view)
    {
        return static_cast<SceneViewAccess *>(view)->m_windowFilters;
    }
};

QByteArray authorizedBinaryPath()
{
#ifdef OMASTATION_TESTING
    const QByteArray testBin = qgetenv("OMASTATION_KWIN_TEST_BINARY");
    if (!testBin.isEmpty()) {
        return testBin;
    }
#endif
    return QByteArray(OMASTATION_BINARY);
}

bool verifyPidMatchesBinary(pid_t pid, const QByteArray &authBin)
{
    if (pid <= 0 || authBin.isEmpty()) {
        return false;
    }
    const QByteArray procExe = "/proc/" + QByteArray::number(static_cast<qint64>(pid)) + "/exe";
    struct stat running{};
    struct stat installed{};
    if (::stat(procExe.constData(), &running) != 0 || ::stat(authBin.constData(), &installed) != 0) {
        return false;
    }
    if (!S_ISREG(installed.st_mode)) {
        return false;
    }
    return running.st_dev == installed.st_dev && running.st_ino == installed.st_ino;
}

bool isAuthorizedOmastation(KWin::ClientConnection *conn)
{
    if (!conn || conn->isSandboxed()) {
        return false;
    }
    const pid_t pid = conn->processId();
    if (pid <= 0) {
        return false;
    }
    const QByteArray authBin = authorizedBinaryPath();
    if (conn->executablePath() != QString::fromUtf8(authBin)) {
        return false;
    }
    return verifyPidMatchesBinary(pid, authBin);
}

bool isAsciiDigits(QStringView sv)
{
    if (sv.isEmpty()) {
        return false;
    }
    for (QChar ch : sv) {
        if (ch < u'0' || ch > u'9') {
            return false;
        }
    }
    return true;
}

std::optional<QString> expectedVirtualRdpOutputName(const QString &requestedName)
{
    const QStringView view(requestedName);
    if (view.startsWith(u"RDP-") && isAsciiDigits(view.mid(4))) {
        return QStringLiteral("Virtual-") + requestedName;
    }
    return std::nullopt;
}

bool isVirtualRdpOutputName(const QString &name)
{
    const QStringView view(name);
    return view.startsWith(u"Virtual-RDP-") && isAsciiDigits(view.mid(12));
}

bool addressInScreencastPlugin(const void *addr)
{
    if (!addr) {
        return false;
    }
    Dl_info info{};
    if (::dladdr(addr, &info) == 0 || !info.dli_fname) {
        return false;
    }
    const QByteArray fname(info.dli_fname);
    return fname == "screencast.so" || fname.endsWith("/screencast.so");
}

using WindowFilterFn = std::function<bool(KWin::Window *)>;

// Inspect libstdc++ std::function layout to verify screencast.so's filter before exempting
// omastation's own Virtual-RDP-* streams; selfTestFilterInspector() fails closed on ABI mismatch.
struct LibstdcxxFunctionView
{
    alignas(void *) unsigned char functor[16];
    void *manager;
    void *invoker;
};

static_assert(sizeof(WindowFilterFn) == sizeof(LibstdcxxFunctionView),
              "Unexpected std::function layout");
static_assert(std::is_trivially_copyable_v<std::optional<pid_t>>,
              "Unexpected std::optional<pid_t> layout");
static_assert(sizeof(std::optional<pid_t>) <= sizeof(LibstdcxxFunctionView::functor),
              "std::optional<pid_t> does not fit inline in std::function");

struct ExtractedFilter
{
    std::optional<pid_t> excludePid;
    void *manager = nullptr;
    void *invoker = nullptr;
    bool valid = false;
};

ExtractedFilter inspectWindowFilter(const WindowFilterFn &fn)
{
    ExtractedFilter out;
    if (!fn) {
        return out;
    }
    LibstdcxxFunctionView raw{};
    std::memcpy(&raw, &fn, sizeof(raw));
    if (!raw.manager || !raw.invoker) {
        return out;
    }
    out.manager = raw.manager;
    out.invoker = raw.invoker;

    struct OptionalPidProbe
    {
        pid_t value;
        uint8_t engaged;
    };
    static_assert(sizeof(std::optional<pid_t>) == sizeof(OptionalPidProbe)
                      || sizeof(std::optional<pid_t>) == 8,
                  "Unexpected std::optional<pid_t> size");
    OptionalPidProbe probe{};
    std::memcpy(&probe, raw.functor, sizeof(probe));
    if (probe.engaged != 0 && probe.engaged != 1) {
        return out;
    }
    if (probe.engaged == 1) {
        out.excludePid = probe.value;
    }
    out.valid = true;
    return out;
}

bool selfTestFilterInspector()
{
    constexpr pid_t kSentinelPid = 0x5A3C1E07;
    const std::optional<pid_t> withPid = kSentinelPid;
    const std::optional<pid_t> withoutPid = std::nullopt;

    const WindowFilterFn fnWith = [withPid](KWin::Window *w) -> bool {
        if (withPid && w && w->pid() == *withPid) {
            return true;
        }
        return w && w->excludeFromCapture();
    };
    const WindowFilterFn fnWithout = [withoutPid](KWin::Window *w) -> bool {
        if (withoutPid && w && w->pid() == *withoutPid) {
            return true;
        }
        return w && w->excludeFromCapture();
    };

    const ExtractedFilter exWith = inspectWindowFilter(fnWith);
    const ExtractedFilter exWithout = inspectWindowFilter(fnWithout);
    if (!exWith.valid || !exWith.excludePid.has_value() || *exWith.excludePid != kSentinelPid) {
        return false;
    }
    if (!exWithout.valid || exWithout.excludePid.has_value()) {
        return false;
    }
    Dl_info selfInfo{};
    if (::dladdr(reinterpret_cast<const void *>(&selfTestFilterInspector), &selfInfo) == 0 || !selfInfo.dli_fname) {
        return false;
    }
    Dl_info invInfo{};
    if (::dladdr(exWith.invoker, &invInfo) == 0 || !invInfo.dli_fname) {
        return false;
    }
    return std::strcmp(selfInfo.dli_fname, invInfo.dli_fname) == 0;
}

}

class OmastationPlugin : public KWin::Plugin
{
    Q_OBJECT

public:
    OmastationPlugin()
    {
        m_filterInspectorOk = selfTestFilterInspector();
        if (!m_filterInspectorOk) {
            qCWarning(OMASTATION_KWIN) << "std::function filter layout self-test failed; protected-window exemption disabled (fail-closed)";
        }

        if (auto *app = KWin::kwinApp()) {
            app->installEventFilter(this);
        }

        m_viewScanTimer.setInterval(10);
        connect(&m_viewScanTimer, &QTimer::timeout, this, &OmastationPlugin::scanSceneViews);

        tryAttachAll();
        QTimer::singleShot(0, this, &OmastationPlugin::tryAttachAll);

        qCInfo(OMASTATION_KWIN) << "omastation KWin plugin loaded (authorized binary:"
                                << QString::fromUtf8(authorizedBinaryPath()) << ")";
    }

    ~OmastationPlugin() override
    {
        m_viewScanTimer.stop();
        if (auto *app = KWin::kwinApp()) {
            app->removeEventFilter(this);
        }
        for (const QPointer<QObject> &parent : m_bellParents) {
            if (parent) {
                parent->removeEventFilter(this);
            }
        }
        m_bellParents.clear();
        restoreAllExemptedViews();
        qCInfo(OMASTATION_KWIN) << "omastation KWin plugin unloaded";
    }

protected:
    bool eventFilter(QObject *watched, QEvent *event) override
    {
        if (event && event->type() == QEvent::ChildAdded
            && (watched == KWin::kwinApp() || m_bellParents.contains(watched))) {
            if (!m_bellScanQueued) {
                m_bellScanQueued = true;
                QMetaObject::invokeMethod(
                    this,
                    [this]() {
                        m_bellScanQueued = false;
                        tryAttachBell();
                    },
                    Qt::QueuedConnection);
            }
        }
        return KWin::Plugin::eventFilter(watched, event);
    }

private:
    struct AuthorizedStream
    {
        QPointer<KWin::ScreencastStreamV1Interface> stream;
        pid_t pid = 0;
        QString expectedOutputName;
    };

    struct ExemptedView
    {
        QPointer<KWin::SceneView> view;
        QPointer<KWin::ScreencastStreamV1Interface> stream;
        WindowFilterFn originalFilter;
    };

    void tryAttachAll()
    {
        tryAttachScene();
        tryAttachScreencast();
        tryAttachBell();
    }

    void tryAttachScene()
    {
        auto *app = KWin::kwinApp();
        if (!app) {
            return;
        }
        KWin::Scene *scene = app->scene();
        if (!scene || scene == m_scene) {
            return;
        }
        m_scene = scene;
        connect(scene, &KWin::Scene::viewAdded, this, &OmastationPlugin::onViewAdded, Qt::UniqueConnection);
        connect(scene, &KWin::Scene::viewRemoved, this, &OmastationPlugin::onViewRemoved, Qt::UniqueConnection);
        qCInfo(OMASTATION_KWIN) << "attached to KWin::Scene";
    }

    void tryAttachScreencast()
    {
        if (m_screencast) {
            return;
        }
        auto *app = KWin::kwinApp();
        if (!app || !app->pluginManager()) {
            return;
        }
        const auto &plugins = app->pluginManager()->*privateMember(PluginManagerPluginsTag{});
        const auto it = plugins.find(QStringLiteral("screencast"));
        if (it == plugins.end() || !it->second) {
            return;
        }
        auto *iface = it->second->findChild<KWin::ScreencastV1Interface *>();
        if (!iface) {
            return;
        }
        m_screencast = iface;
        connect(iface,
                &KWin::ScreencastV1Interface::virtualOutputScreencastRequested,
                this,
                &OmastationPlugin::onVirtualOutputScreencastRequested,
                Qt::UniqueConnection);
        qCInfo(OMASTATION_KWIN) << "attached to KWin::ScreencastV1Interface";
    }

    void tryAttachBell()
    {
        auto *app = KWin::kwinApp();
        if (!app) {
            return;
        }
        const auto bells = app->findChildren<KWin::XdgSystemBellV1Interface *>();
        for (KWin::XdgSystemBellV1Interface *bell : bells) {
            if (!bell || m_attachedBells.contains(bell)) {
                continue;
            }
            m_attachedBells.insert(bell);
            if (QObject *parent = bell->parent(); parent && parent != app && !m_bellParents.contains(parent)) {
                m_bellParents.push_back(parent);
                parent->installEventFilter(this);
            }
            connect(bell, &KWin::XdgSystemBellV1Interface::ring, this, &OmastationPlugin::onBellRing, Qt::UniqueConnection);
            connect(bell, &KWin::XdgSystemBellV1Interface::ringSurface, this, &OmastationPlugin::onBellRingSurface, Qt::UniqueConnection);
            connect(bell, &QObject::destroyed, this, [this, bell]() {
                m_attachedBells.remove(bell);
            });
            qCInfo(OMASTATION_KWIN) << "attached to KWin::XdgSystemBellV1Interface";
        }
    }
    void onVirtualOutputScreencastRequested(KWin::ScreencastStreamV1Interface *stream,
                                            const QString &name,
                                            const QString & ,
                                            const QSize & ,
                                            double ,
                                            KWin::ScreencastV1Interface::CursorMode )
    {
        if (!m_scene) {
            tryAttachScene();
        }
        if (!m_filterInspectorOk || !stream) {
            return;
        }
        const auto expectedOutput = expectedVirtualRdpOutputName(name);
        if (!expectedOutput.has_value()) {
            return;
        }
        KWin::ClientConnection *conn = stream->connection();
        if (!isAuthorizedOmastation(conn)) {
            qCWarning(OMASTATION_KWIN) << "ignoring virtual-output exemption request for" << name
                                       << "from unauthorized client pid=" << (conn ? conn->processId() : 0)
                                       << "exe=" << (conn ? conn->executablePath() : QStringLiteral("<null>"));
            return;
        }

        const pid_t pid = conn->processId();
        AuthorizedStream entry;
        entry.stream = stream;
        entry.pid = pid;
        entry.expectedOutputName = *expectedOutput;
        m_authorizedStreams.push_back(entry);

        qCInfo(OMASTATION_KWIN) << "authorized protected-window exemption for pid=" << pid
                                << "output=" << *expectedOutput;

        auto cleanup = [this, stream]() {
            removeAuthorizedStream(stream);
        };
        connect(stream, &KWin::ScreencastStreamV1Interface::finished, this, cleanup);
        connect(stream, &QObject::destroyed, this, cleanup);

        scanSceneViews();
        updateViewScanTimer();
    }

    void removeAuthorizedStream(KWin::ScreencastStreamV1Interface *stream)
    {
        bool removed = false;
        for (int i = m_authorizedStreams.size() - 1; i >= 0; --i) {
            if (m_authorizedStreams[i].stream.isNull() || m_authorizedStreams[i].stream.data() == stream) {
                m_authorizedStreams.removeAt(i);
                removed = true;
            }
        }
        if (removed) {
            restoreViewsForStream(stream);
            updateViewScanTimer();
        }
    }

    bool streamHasExemptedView(const KWin::ScreencastStreamV1Interface *stream) const
    {
        for (auto it = m_exemptedViews.constBegin(); it != m_exemptedViews.constEnd(); ++it) {
            if (!it->view.isNull() && it->stream.data() == stream) {
                return true;
            }
        }
        return false;
    }

    void updateViewScanTimer()
    {
        bool needsScan = false;
        for (const AuthorizedStream &auth : m_authorizedStreams) {
            if (!auth.stream.isNull() && !streamHasExemptedView(auth.stream.data())) {
                needsScan = true;
                break;
            }
        }
        if (needsScan) {
            if (!m_viewScanTimer.isActive()) {
                m_viewScanTimer.start();
            }
        } else {
            m_viewScanTimer.stop();
        }
    }

    void scanSceneViews()
    {
        if (!m_filterInspectorOk || m_authorizedStreams.isEmpty()) {
            m_viewScanTimer.stop();
            return;
        }
        if (!m_scene) {
            tryAttachScene();
            if (!m_scene) {
                return;
            }
        }
        for (KWin::SceneView *view : m_scene->sceneViews()) {
            maybeExemptView(view);
        }
        updateViewScanTimer();
    }

    void onViewAdded(KWin::SceneView *view)
    {
        if (!m_filterInspectorOk || !view) {
            return;
        }
        if (!m_screencast) {
            tryAttachScreencast();
        }
        if (m_authorizedStreams.isEmpty()) {
            return;
        }
        QMetaObject::invokeMethod(
            this,
            [this, viewPtr = QPointer<KWin::SceneView>(view)]() {
                maybeExemptView(viewPtr);
                updateViewScanTimer();
            },
            Qt::QueuedConnection);
    }

    void onViewRemoved(KWin::RenderView *view)
    {
        if (!view) {
            return;
        }
        if (m_exemptedViews.remove(static_cast<KWin::SceneView *>(view)) > 0) {
            updateViewScanTimer();
        }
    }

    void maybeExemptView(const QPointer<KWin::SceneView> &viewPtr)
    {
        KWin::SceneView *view = viewPtr.data();
        if (!view || !m_filterInspectorOk || m_authorizedStreams.isEmpty()) {
            return;
        }
        if (m_exemptedViews.contains(view)) {
            return;
        }
        if (view->backendOutput() != nullptr) {
            return;
        }
        KWin::LogicalOutput *output = view->logicalOutput();
        if (!output) {
            return;
        }
        const QString outName = output->name();
        if (!isVirtualRdpOutputName(outName)) {
            return;
        }

        void *vtablePtr = nullptr;
        std::memcpy(&vtablePtr, view, sizeof(vtablePtr));
        if (!addressInScreencastPlugin(vtablePtr)) {
            qCDebug(OMASTATION_KWIN) << "skip view on" << outName << ": vtable not in screencast.so";
            return;
        }

        auto &filters = SceneViewAccess::windowFilters(view);
        if (filters.size() != 1) {
            qCDebug(OMASTATION_KWIN) << "skip view on" << outName << ": filters.size()=" << filters.size();
            return;
        }

        const ExtractedFilter extracted = inspectWindowFilter(filters[0]);
        if (!extracted.valid || !extracted.excludePid.has_value()) {
            qCDebug(OMASTATION_KWIN) << "skip view on" << outName
                                     << ": valid=" << extracted.valid << "hasPid=" << extracted.excludePid.has_value();
            return;
        }
        if (!addressInScreencastPlugin(extracted.manager) || !addressInScreencastPlugin(extracted.invoker)) {
            qCDebug(OMASTATION_KWIN) << "skip view on" << outName << ": filter functor not in screencast.so";
            return;
        }

        const pid_t filterPid = *extracted.excludePid;
        QPointer<KWin::ScreencastStreamV1Interface> matchedStream;
        for (const AuthorizedStream &auth : m_authorizedStreams) {
            if (!auth.stream.isNull() && auth.pid == filterPid && auth.expectedOutputName == outName) {
                matchedStream = auth.stream;
                break;
            }
        }
        if (matchedStream.isNull()) {
            qCDebug(OMASTATION_KWIN) << "skip view on" << outName << ": filterPid=" << filterPid << "not authorized";
            return;
        }

        if (!verifyPidMatchesBinary(filterPid, authorizedBinaryPath())) {
            qCDebug(OMASTATION_KWIN) << "skip view on" << outName << ": pid=" << filterPid << "exe mismatch";
            return;
        }

        ExemptedView record;
        record.view = view;
        record.stream = matchedStream;
        record.originalFilter = std::move(filters[0]);

        filters[0] = [filterPid](KWin::Window *window) -> bool {
            return window && window->pid() == filterPid;
        };

        m_exemptedViews.insert(view, std::move(record));
        connect(view, &QObject::destroyed, this, [this, view]() {
            if (m_exemptedViews.remove(view) > 0) {
                updateViewScanTimer();
            }
        });

        if (m_scene) {
            m_scene->addRepaintFull();
        }
        qCInfo(OMASTATION_KWIN) << "exempted SceneView on" << outName << "for omastation pid=" << filterPid;
        updateViewScanTimer();
    }

    void restoreViewsForStream(KWin::ScreencastStreamV1Interface *stream)
    {
        bool restoredAny = false;
        for (auto it = m_exemptedViews.begin(); it != m_exemptedViews.end();) {
            if (it->stream.isNull() || it->stream.data() == stream) {
                if (KWin::SceneView *view = it->view.data()) {
                    auto &filters = SceneViewAccess::windowFilters(view);
                    if (!filters.isEmpty()) {
                        filters[0] = std::move(it->originalFilter);
                    }
                    restoredAny = true;
                }
                it = m_exemptedViews.erase(it);
            } else {
                ++it;
            }
        }
        if (restoredAny && m_scene) {
            m_scene->addRepaintFull();
        }
    }

    void restoreAllExemptedViews()
    {
        bool restoredAny = false;
        for (auto it = m_exemptedViews.begin(); it != m_exemptedViews.end(); ++it) {
            if (KWin::SceneView *view = it->view.data()) {
                auto &filters = SceneViewAccess::windowFilters(view);
                if (!filters.isEmpty()) {
                    filters[0] = std::move(it->originalFilter);
                }
                restoredAny = true;
            }
        }
        m_exemptedViews.clear();
        m_authorizedStreams.clear();
        if (restoredAny && m_scene) {
            m_scene->addRepaintFull();
        }
    }

    void onBellRing(KWin::ClientConnection * )
    {
        emitBellDbusSignal();
    }

    void onBellRingSurface(KWin::SurfaceInterface * )
    {
        emitBellDbusSignal();
    }

    void emitBellDbusSignal()
    {
        QDBusMessage msg = QDBusMessage::createSignal(
            QStringLiteral("/org/omastation/KWinBell"),
            QStringLiteral("org.omastation.KWinBell"),
            QStringLiteral("Ring"));
        QDBusConnection::sessionBus().send(msg);
    }

    bool m_filterInspectorOk = false;
    bool m_bellScanQueued = false;
    QTimer m_viewScanTimer;
    QPointer<KWin::Scene> m_scene;
    QPointer<KWin::ScreencastV1Interface> m_screencast;
    QVector<QPointer<QObject>> m_bellParents;
    QSet<KWin::XdgSystemBellV1Interface *> m_attachedBells;
    QVector<AuthorizedStream> m_authorizedStreams;
    QHash<KWin::SceneView *, ExemptedView> m_exemptedViews;
};

class OmastationPluginFactory : public KWin::PluginFactory
{
    Q_OBJECT
    Q_PLUGIN_METADATA(IID PluginFactory_iid FILE "metadata.json")
    Q_INTERFACES(KWin::PluginFactory)

public:
    explicit OmastationPluginFactory() = default;

    std::unique_ptr<KWin::Plugin> create() const override
    {
        return std::make_unique<OmastationPlugin>();
    }
};

#include "omastation-kwin.moc"
