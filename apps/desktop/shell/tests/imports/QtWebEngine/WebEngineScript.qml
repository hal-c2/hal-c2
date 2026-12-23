import QtQuick

QtObject {
    enum InjectionPoint { Deferred, DocumentReady, DocumentCreation }
    enum WorldId { MainWorld, ApplicationWorld, UserWorld }
}
