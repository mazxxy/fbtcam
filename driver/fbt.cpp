// Rastreadores de corpo para o SteamVR. Le de memoria compartilhada o que o FBT do PC escreve a 90 Hz.
// Assim quadril e pes nascem no MESMO espaco do headset: nao ha cabeca para alinhar nem altura para acertar.
#include <openvr_driver.h>
#include <windows.h>
#include <atomic>
#include <cmath>
#include <cstring>
#include <string>
#include <thread>
using namespace vr;

#pragma pack(push, 8)
struct Parte { uint32_t vale, sobra; double p[3], q[4], v[3], w[3]; };                 // q = w x y z; tudo no espaco cru do SteamVR
struct Mesa { uint32_t marca, versao; volatile uint32_t seq; uint32_t n; double qpc; Parte partes[8]; };
#pragma pack(pop)
static_assert(sizeof(Parte) == 112 && sizeof(Mesa) == 24 + 8 * 112, "igual ao vrdriver.py");
static const uint32_t MARCA = 0x32544246;                                                // "FBT2"

static double agora() { static double f = [] { LARGE_INTEGER x; QueryPerformanceFrequency(&x); return double(x.QuadPart); }(); LARGE_INTEGER t; QueryPerformanceCounter(&t); return t.QuadPart / f; }

struct Papel { const char *serie, *papel; };
static const Papel PAPEIS[8] = {
    {"FBT-quadril", "TrackerRole_Waist"}, {"FBT-pe-esquerdo", "TrackerRole_LeftFoot"}, {"FBT-pe-direito", "TrackerRole_RightFoot"},
    {"FBT-joelho-esquerdo", "TrackerRole_LeftKnee"}, {"FBT-joelho-direito", "TrackerRole_RightKnee"}, {"FBT-peito", "TrackerRole_Chest"}, {}, {}};

class Rastreador : public ITrackedDeviceServerDriver {
public:
    std::atomic<uint32_t> id{k_unTrackedDeviceIndexInvalid};
    const Papel *papel = nullptr;
    DriverPose_t pose = vazia();

    static DriverPose_t vazia() {
        DriverPose_t p{}; p.qWorldFromDriverRotation.w = p.qDriverFromHeadRotation.w = p.qRotation.w = 1;
        p.result = TrackingResult_Running_OutOfRange; p.poseIsValid = false; p.deviceIsConnected = true; return p;
    }
    EVRInitError Activate(uint32_t i) override {
        auto *h = VRProperties(); auto c = h->TrackedDeviceToPropertyContainer(i);
        h->SetStringProperty(c, Prop_TrackingSystemName_String, "fbt");
        h->SetStringProperty(c, Prop_ManufacturerName_String, "HTC");
        h->SetStringProperty(c, Prop_ModelNumber_String, "Vive Tracker Pro MV");
        h->SetStringProperty(c, Prop_SerialNumber_String, papel->serie);
        h->SetStringProperty(c, Prop_RenderModelName_String, "{htc}vr_tracker_vive_1_0");
        h->SetStringProperty(c, Prop_InputProfilePath_String, "{htc}/input/vive_tracker_profile.json");
        h->SetStringProperty(c, Prop_ControllerType_String, "vive_tracker");
        std::string reg = std::string("fbt/") + papel->serie;
        h->SetStringProperty(c, Prop_RegisteredDeviceType_String, reg.c_str());
        h->SetInt32Property(c, Prop_ControllerRoleHint_Int32, TrackedControllerRole_OptOut);
        h->SetBoolProperty(c, Prop_WillDriftInYaw_Bool, false);
        h->SetBoolProperty(c, Prop_DeviceProvidesBatteryStatus_Bool, false);
        h->SetBoolProperty(c, Prop_NeverTracked_Bool, false);
        h->SetUint64Property(c, Prop_CurrentUniverseId_Uint64, 2);
        // o papel so e escrito uma vez: se a pessoa trocar no SteamVR, vale a escolha dela
        std::string chave = "/devices/" + reg; char tem[64] = ""; EVRSettingsError e = VRSettingsError_None;
        VRSettings()->GetString(k_pch_Trackers_Section, chave.c_str(), tem, sizeof tem, &e);
        if (e != VRSettingsError_None || !tem[0]) VRSettings()->SetString(k_pch_Trackers_Section, chave.c_str(), papel->papel);
        id = i; return VRInitError_None;
    }
    void Deactivate() override { id = k_unTrackedDeviceIndexInvalid; }
    void EnterStandby() override {}
    void *GetComponent(const char *) override { return nullptr; }
    void DebugRequest(const char *, char *r, uint32_t n) override { if (n) r[0] = 0; }
    DriverPose_t GetPose() override { return pose; }
    void manda() { uint32_t i = id; if (i != k_unTrackedDeviceIndexInvalid) VRServerDriverHost()->TrackedDevicePoseUpdated(i, pose, sizeof pose); }
};

class Provedor : public IServerTrackedDeviceProvider {
    Rastreador r[8]; bool posto[8] = {}; std::thread fio; std::atomic<bool> vivo{false}; HANDLE mapa = nullptr, sinal = nullptr; Mesa *mesa = nullptr;

    // o FBT cria as duas coisas; os nomes sao da sessao do usuario
    bool abre() {
        if (mesa) return true;
        mapa = OpenFileMappingA(FILE_MAP_READ, FALSE, "Local\\FBTObliq"); if (!mapa) return false;
        mesa = (Mesa *)MapViewOfFile(mapa, FILE_MAP_READ, 0, 0, sizeof(Mesa)); if (!mesa) { CloseHandle(mapa); mapa = nullptr; return false; }
        sinal = OpenEventA(SYNCHRONIZE, FALSE, "Local\\FBTObliqNovo"); VRDriverLog()->Log("fbt: mesa aberta"); return true;
    }
    void fecha() { if (mesa) UnmapViewOfFile(mesa); if (mapa) CloseHandle(mapa); if (sinal) CloseHandle(sinal); mesa = nullptr; mapa = sinal = nullptr; }

    // copia inteira ou nada: o contador fica impar enquanto o FBT escreve
    bool le(Mesa &m) {
        for (int k = 0; k < 8; k++) {
            uint32_t a = mesa->seq; MemoryBarrier(); if (a & 1) { YieldProcessor(); continue; }
            memcpy(&m, (const void *)mesa, sizeof m); MemoryBarrier();
            if (mesa->seq == a) return m.marca == MARCA && m.versao == 1 && m.n <= 8;
        }
        return false;
    }
    void roda() {
        SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_HIGHEST); uint32_t ult = 0; double visto = -1; bool sumiu = true; Mesa m;
        while (vivo) {
            if (!abre()) { Sleep(500); continue; }
            if (sinal) WaitForSingleObject(sinal, 50); else Sleep(5);
            double t = agora();
            if (le(m) && m.seq != ult && t - m.qpc < .25 && t - m.qpc > -.05) {
                ult = m.seq; visto = t; sumiu = false;
                for (uint32_t i = 0; i < m.n; i++) {
                    const Parte &x = m.partes[i]; const bool vale = x.vale && boa(x); if (!PAPEIS[i].serie || (!vale && !posto[i])) continue;
                    if (!posto[i]) { posto[i] = true; r[i].papel = &PAPEIS[i]; VRServerDriverHost()->TrackedDeviceAdded(PAPEIS[i].serie, TrackedDeviceClass_GenericTracker, &r[i]); }
                    DriverPose_t p = Rastreador::vazia();
                    if (vale) {
                        p.poseTimeOffset = m.qpc - t; p.poseIsValid = true; p.result = TrackingResult_Running_OK;
                        for (int k = 0; k < 3; k++) { p.vecPosition[k] = x.p[k]; p.vecVelocity[k] = x.v[k]; p.vecAngularVelocity[k] = x.w[k]; }
                        p.qRotation = {x.q[0], x.q[1], x.q[2], x.q[3]};
                    } else p = parada(r[i].pose);
                    r[i].pose = p; r[i].manda();
                }
            } else if (!sumiu && t - visto > .15) {                 // o FBT fechou ou travou: fica onde estava e avisa que perdeu
                sumiu = true; todas(true); fecha();                  // se o FBT voltar, a mesa e outra
            } else if (!sumiu && t - visto > .045) todas(false);     // engasgou: para de adiantar
        }
        fecha();
    }
    void todas(bool perdeu) { for (int i = 0; i < 8; i++) if (posto[i]) { r[i].pose = parada(r[i].pose, perdeu); r[i].manda(); } }
    static bool boa(const Parte &x) {
        double q = 0, s = 0; for (double k : x.q) q += k * k; for (int k = 0; k < 3; k++) s += fabs(x.p[k]) + fabs(x.v[k]) + fabs(x.w[k]);
        return std::isfinite(q) && std::isfinite(s) && fabs(q - 1) < .01 && s < 1000;
    }
    static DriverPose_t parada(DriverPose_t p, bool perdeu = true) { if (perdeu) p.result = TrackingResult_Running_OutOfRange; p.poseTimeOffset = 0; for (int k = 0; k < 3; k++) p.vecVelocity[k] = p.vecAngularVelocity[k] = 0; return p; }
public:
    EVRInitError Init(IVRDriverContext *c) override { VR_INIT_SERVER_DRIVER_CONTEXT(c); VRDriverLog()->Log("fbt: pronto"); vivo = true; fio = std::thread([this] { roda(); }); return VRInitError_None; }
    void Cleanup() override { vivo = false; if (fio.joinable()) fio.join(); VR_CLEANUP_SERVER_DRIVER_CONTEXT(); }
    const char *const *GetInterfaceVersions() override { return k_InterfaceVersions; }
    void RunFrame() override {}
    bool ShouldBlockStandbyMode() override { return false; }
    void EnterStandby() override {}
    void LeaveStandby() override {}
};
static Provedor provedor;

extern "C" __declspec(dllexport) void *HmdDriverFactory(const char *nome, int *erro) {
    if (!strcmp(nome, IServerTrackedDeviceProvider_Version)) return &provedor;
    if (erro) *erro = VRInitError_Init_InterfaceNotFound;
    return nullptr;
}
