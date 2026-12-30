package fixture.app.lombok;

public class Uses {
    public static String all() {
        Person person = new Person("ann");
        person.setActive(true);
        Order order = Order.builder().id("1").item("a").items(java.util.List.of("b")).build();
        Order changed = order.toBuilder().priority(2).build();
        Truck truck = Truck.builder().plate("X").axles(3).build();
        Money money = new Money(1, "EUR").withCents(2);
        Service service = new Service(person);
        service.run();
        Service.Named named = new Service.Named("x", "y");
        return person.getName() + person.isActive() + changed.getItems() + truck.getPlate() + truck.getAxles()
                + money.getCents() + Color.RED.getHex() + Text.shout("hi") + service.getSummary() + Service.fields()
                + named + Order.builder().clearItems().build().getPriority();
    }
}
