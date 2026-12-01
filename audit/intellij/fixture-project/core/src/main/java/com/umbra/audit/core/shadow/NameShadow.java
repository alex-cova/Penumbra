package com.umbra.audit.core.shadow;

import com.umbra.audit.api.Named;

public final class NameShadow implements Named {
    private final String name;

    public NameShadow(String name) {
        this.name = name;
    }

    @Override
    public String name/*CARET:method-name*/() {
        String name = "name";
        return name;
    }
}
