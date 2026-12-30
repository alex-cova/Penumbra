package fixture.app.lombok;

import lombok.Value;
import lombok.With;

@Value
public class Money {
    @With
    long cents;
    String currency;
}
