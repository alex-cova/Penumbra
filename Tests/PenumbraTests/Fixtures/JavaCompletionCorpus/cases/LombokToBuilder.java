//! receiver: com.acme.cases.Order.OrderBuilder
//! contains: id, build
package com.acme.cases;

import lombok.Builder;

@Builder(toBuilder = true)
class Order {
    String id;
}

class LombokToBuilder {
    void test(Order order) {
        order.toBuilder()./*|*/
    }
}
