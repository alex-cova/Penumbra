package fixture.app.processors;

import org.immutables.value.Value;

@Value.Immutable
public interface Point {
    int x();

    int y();
}
