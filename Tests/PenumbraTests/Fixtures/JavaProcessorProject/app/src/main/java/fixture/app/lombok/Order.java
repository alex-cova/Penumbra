package fixture.app.lombok;

import java.util.List;
import lombok.Builder;
import lombok.Singular;
import lombok.Value;

@Value
@Builder(toBuilder = true)
public class Order {
    String id;
    @Singular
    List<String> items;
    @Builder.Default
    int priority = 1;
}
