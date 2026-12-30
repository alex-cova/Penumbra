package fixture.app.lombok;

import lombok.Getter;
import lombok.RequiredArgsConstructor;

@Getter
@RequiredArgsConstructor
public enum Color {
    RED("#f00"), GREEN("#0f0");

    private final String hex;
}
