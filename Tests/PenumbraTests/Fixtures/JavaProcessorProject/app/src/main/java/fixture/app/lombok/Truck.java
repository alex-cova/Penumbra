package fixture.app.lombok;

import lombok.Getter;
import lombok.experimental.SuperBuilder;

@Getter
@SuperBuilder
public class Truck extends Vehicle {
    private final int axles;
}
