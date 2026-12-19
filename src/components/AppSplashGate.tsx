import React from 'react';
import { hideAppSplash } from '../utils/appSplash';

// src/components/AppSplashGate.tsx
// Wraps the root: once the first frame has mounted, remove the initial loading veil so it fades to the
// already rendered interface. The old cursor-swarm launch animation has been removed entirely.

const AppSplashGate: React.FC<{ children: React.ReactNode }> = ({ children }) => {
    React.useEffect(() => {
        hideAppSplash();
    }, []);

    return <>{children}</>;
};

export default AppSplashGate;
