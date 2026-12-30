package fixture.app.processors;

public class Uses {
    public static String all(Object value) {
        UserDto dto = UserMapper.INSTANCE.toDto(new User("ann", "ann@example.org"));
        String greeting = DaggerAppComponent.create().greeter().greet(dto.getLogin());
        Point point = ImmutablePoint.builder().x(1).y(2).build();
        String attribute = Account_.owner.getName() + Account_.OWNER;
        String widget = WidgetInfo.text();
        if (value instanceof String _) {
            return greeting + point.x() + attribute + widget + dto.getEmail();
        }
        return greeting + ImmutablePoint.copyOf(point).withX(3);
    }
}
