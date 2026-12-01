package com.umbra.audit.app;

import org.junit.jupiter.api.Test;

import static org.junit.jupiter.api.Assertions.assertEquals;

public final class WidgetCounterTest {
    @Test
    void countsWidgets() {
        assertEquals(2, new WidgetCounter().count());
    }

    @Test
    void labelsStayStable() {
        assertEquals(7, com.umbra.audit.core.safe.UsedHelper.answer());
    }
}
