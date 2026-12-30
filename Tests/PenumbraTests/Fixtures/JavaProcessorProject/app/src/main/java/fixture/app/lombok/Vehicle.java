package fixture.app.lombok;

import lombok.Getter;
import lombok.experimental.SuperBuilder;

@Getter
@SuperBuilder
public class Vehicle {
    private final String plate;
}
