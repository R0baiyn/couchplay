#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include <string>

#include "flutter_window.h"
#include "utils.h"

namespace {

// Nom du mutex d'instance unique (D-113), dans l'espace de la session : une
// seule CouchPlay par utilisateur, installée et portable comprises. Vide
// sous COUCHPLAY_TEST_HIDDEN (les parcours de test tournent même si une
// CouchPlay est ouverte), sauf avec COUCHPLAY_TEST_SINGLE_INSTANCE, qui
// rallume la règle sous un nom à part, suffixé de sa valeur.
std::wstring SingleInstanceName() {
  if (::GetEnvironmentVariable(L"COUCHPLAY_TEST_HIDDEN", nullptr, 0) == 0) {
    return L"Local\\CouchPlay";
  }
  wchar_t proof[64];
  DWORD length = ::GetEnvironmentVariable(L"COUCHPLAY_TEST_SINGLE_INSTANCE",
                                          proof, 64);
  if (length == 0 || length >= 64) return L"";
  return L"Local\\CouchPlay-test-" + std::wstring(proof, length);
}

// Fenêtre de la 1re instance : celle qui porte la propriété [name].
BOOL CALLBACK FindInstanceWindow(HWND window, LPARAM found) {
  auto *target = reinterpret_cast<std::pair<const wchar_t *, HWND> *>(found);
  if (::GetProp(window, target->first) == nullptr) return TRUE;
  target->second = window;
  return FALSE;
}

// Remet au premier plan la fenêtre de la 1re instance, restaurée si réduite.
// Le 2e lancement vient d'un clic : il a le premier plan et peut le donner.
// Sous COUCHPLAY_TEST_HIDDEN, rien : la fenêtre de test reste cachée.
void ActivateFirstInstance(const wchar_t *name) {
  if (::GetEnvironmentVariable(L"COUCHPLAY_TEST_HIDDEN", nullptr, 0) != 0) {
    return;
  }
  std::pair<const wchar_t *, HWND> target(name, nullptr);
  ::EnumWindows(FindInstanceWindow, reinterpret_cast<LPARAM>(&target));
  if (target.second == nullptr) return;
  if (::IsIconic(target.second)) ::ShowWindow(target.second, SW_RESTORE);
  ::SetForegroundWindow(target.second);
}

}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // Avant tout le reste, Dart compris : une 2e instance quitte sans rien lire
  // ni écrire. Handle non hérité, gardé jusqu'à la fin du processus : le
  // système le ferme à la sortie, avant que le script de mise à jour ne voie
  // le processus disparaître et relance l'app.
  const std::wstring instance_name = SingleInstanceName();
  if (!instance_name.empty()) {
    ::CreateMutex(nullptr, FALSE, instance_name.c_str());
    if (::GetLastError() == ERROR_ALREADY_EXISTS) {
      ActivateFirstInstance(instance_name.c_str());
      return EXIT_SUCCESS;
    }
  }

  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  flutter::DartProject project(L"data");

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(1280, 720);
  if (!window.Create(L"CouchPlay", origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);
  if (!instance_name.empty()) {
    ::SetProp(window.GetHandle(), instance_name.c_str(), window.GetHandle());
  }

  // Parcours de test (integration_test) seulement : fenêtre hors de l'écran,
  // sans focus ni bouton dans la barre des tâches. Ni masquée ni réduite :
  // Flutter cesserait de dessiner. Un plein écran la ramènerait à l'écran.
  if (::GetEnvironmentVariable(L"COUCHPLAY_TEST_HIDDEN", nullptr, 0) != 0) {
    HWND handle = window.GetHandle();
    ::SetWindowLongPtr(handle, GWL_EXSTYLE,
                       ::GetWindowLongPtr(handle, GWL_EXSTYLE) |
                           WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE);
    ::SetWindowPos(handle, nullptr, -32000, -32000, 0, 0,
                   SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE);
  }

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  return EXIT_SUCCESS;
}
