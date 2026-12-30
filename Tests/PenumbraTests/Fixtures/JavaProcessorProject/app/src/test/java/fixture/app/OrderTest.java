package fixture.app;

import static org.junit.jupiter.api.Assertions.assertEquals;

import fixture.app.lombok.Order;
import fixture.app.lombok.Uses;
import lombok.val;
import org.junit.jupiter.api.Test;

class OrderTest {
    @Test
    void buildsOrders() {
        val order = Order.builder().id("2").build();
        assertEquals(1, order.getPriority());
        assertEquals("2", order.getId());
        Uses.all();
    }
}
