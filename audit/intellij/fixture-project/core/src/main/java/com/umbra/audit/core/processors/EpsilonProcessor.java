package com.umbra.audit.core.processors;

import com.umbra.audit.api.Widget;
import com.umbra.audit.api.WidgetProcessor;

public final class EpsilonProcessor implements WidgetProcessor {
    @Override
    public Widget apply/*CARET:epsilon-apply*/(Widget input) {
        return new Widget(input.id() + "-epsilon", input.label(), input.weight() + 1);
    }
}
