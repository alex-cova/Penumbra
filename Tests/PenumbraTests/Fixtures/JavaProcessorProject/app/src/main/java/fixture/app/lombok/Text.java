package fixture.app.lombok;

import lombok.experimental.UtilityClass;

@UtilityClass
public class Text {
    public String shout(String value) {
        return value.toUpperCase();
    }
}
