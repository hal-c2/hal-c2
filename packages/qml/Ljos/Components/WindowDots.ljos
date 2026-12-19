// The three dots at the start of a mockup's bar.
import Ljos.Ui
import Ljos.Core
import Ljos.Layout

Row {
    id: dots

    // The dots' colour; a mockup gives its own `dots`.
    property color color: Look.mix(Look.base300, Look.baseContent, 0.25)

    spacing: 8
    Accessible.ignored: true
    Repeater {
        model: 3
        Rectangle {
            required property int index
            objectName: dots.objectName.length > 0 ? `${dots.objectName}-${index}` : ""
            width: 12
            height: 12
            radius: 6
            fill: dots.color
        }
    }
}
