package com.umbra.audit.core.processors;

import com.umbra.audit.api.Widget;
import com.umbra.audit.api.WidgetProcessor;

public final class DeltaProcessor implements WidgetProcessor {
    @Override
    public Widget apply/*CARET:delta-apply*/(Widget input) {
        return new Widget(input.id() + "-delta", input.label(), input.weight() + 1);
    }
}
