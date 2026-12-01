package com.umbra.audit.app;

import com.umbra.audit.core.move.Movable;
import com.umbra.audit.core.safe.UsedHelper;

public final class MovableUser {
    public String describe() {
        return new Movable().id() + UsedHelper.answer();
    }
}
