package fixture.app.processors;

import javax.inject.Inject;

public class Greeter {
    @Inject
    public Greeter() {
    }

    public String greet(String name) {
        return "hello " + name;
    }
}
