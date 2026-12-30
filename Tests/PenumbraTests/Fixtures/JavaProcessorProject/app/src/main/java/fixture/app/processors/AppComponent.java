package fixture.app.processors;

import dagger.Component;

@Component
public interface AppComponent {
    Greeter greeter();
}
