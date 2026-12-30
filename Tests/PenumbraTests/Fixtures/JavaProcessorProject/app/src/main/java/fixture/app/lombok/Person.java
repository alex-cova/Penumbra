package fixture.app.lombok;

import lombok.Data;

@Data
public class Person {
    private final String name;
    private int age;
    private boolean active;
}
