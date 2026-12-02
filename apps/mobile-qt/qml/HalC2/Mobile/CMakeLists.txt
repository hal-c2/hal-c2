# The phone's own QML: its root and the screens only a phone has. The qmldir is
# hand-written (no `prefer` line), as the bricks' is, so the directory works
# compiled into the binary and as a disk import path for hot reload.
set(hal_c2_mobile_qml_files
    AddProjectDialog.qml
    FlowsScreen.qml
    HomeScreen.qml
    MobileBar.qml
    MobileButton.qml
    MobileIconButton.qml
    MobileMenu.qml
    MobileShell.qml
    MobileSurface.qml
    PairingScreen.qml
    RenameThreadDialog.qml
    ScanScreen.qml
    SettingsScreen.qml
    SpaceBlockRow.qml
    SpaceCommentsView.qml
    SpaceDeckView.qml
    SpaceHistoryView.qml
    SpaceLinksView.qml
    SpaceListRow.qml
    SpacePageView.qml
    SpaceImagesView.qml
    SpacePagesView.qml
    SpaceScreen.qml
    SpaceSheet.qml
    SpaceSlideRow.qml
    SpaceTextDialog.qml
    SpaceVersionScreen.qml
    TerminalContextSheet.qml
    TerminalScreen.qml
    ThreadScreen.qml
)
include("${CMAKE_CURRENT_SOURCE_DIR}/../../../../../packages/qml/cmake/QmldirCheck.cmake")
hal_c2_check_qmldir(${hal_c2_mobile_qml_files} qmldir)
qt_add_qml_module(hal_c2_mobile
  URI HalC2.Mobile
  VERSION 1.0
  STATIC
  NO_GENERATE_QMLDIR
  NO_PLUGIN_OPTIONAL
  QML_FILES
    ${hal_c2_mobile_qml_files}
  RESOURCES
    qmldir
)
