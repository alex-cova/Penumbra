//! receiver: com.acme.model.User
//! receiverType: com.acme.model.User
//! oracle-completion: zzProbe()
//! contains: getName
package com.acme.cases;

import com.acme.model.*;
import com.acme.service.*;
import java.util.*;
import java.util.function.*;
import java.util.stream.*;

class LamBlockLocalReturn {
    void test(List<String> ids, UserService service) {
        ids.stream().map(id -> {
            var found = new User(id, id);
            return found;
        }).sorted((a, b) -> a./*|*/).count();
    }
}
